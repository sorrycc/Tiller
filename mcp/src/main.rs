//! MCP server over stdio that the agent CLI launches. Speaks newline-delimited
//! JSON-RPC. Each browser tool becomes one or more requests to the running
//! Tiller app over its control socket (see `tiller_mcp::browser`).

use tiller_mcp::browser::{Browser, Output};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    io::{self, BufRead, Write},
    sync::{Arc, Mutex, mpsc},
    thread,
};

const PROTOCOL_VERSION: &str = "2025-06-18";
const INSTRUCTIONS: &str = "Controls the Tiller web browser the user is looking at. \
Call read_page to see a page's text and its numbered interactive elements, then pass \
an element's ref to click, type or select. Pass read true to an action to get the page \
back with it. Without a tab_id, read_page, find_text and screenshot read the user's selected tab, \
and tools that change a page (navigate, click, type, select, eval_js and the like) are refused. new_tab opens \
a tab behind the user's, grouped with the other tabs of this task: keep the id it returns \
and pass it as tab_id to every later call. Tabs never come to the front; every tool works \
in a tab behind the user's.";

/// Requests the client cancelled, by id, and whether it closed stdin.
#[derive(Default)]
struct Cancels {
    ids: HashSet<String>,
    closed: bool,
}

fn main() -> io::Result<()> {
    // Requests are read on their own thread, so a cancellation, or the agent
    // going away, reaches a run_task still working on an earlier one.
    let cancels = Arc::new(Mutex::new(Cancels::default()));
    let (sender, requests) = mpsc::channel::<Value>();
    let reader_cancels = cancels.clone();
    thread::spawn(move || {
        for line in io::stdin().lock().lines() {
            let Ok(line) = line else { break };
            let Ok(req) = serde_json::from_str::<Value>(&line) else { continue };
            if req["method"] == "notifications/cancelled" {
                reader_cancels.lock().unwrap().ids.insert(req["params"]["requestId"].to_string());
            } else if sender.send(req).is_err() {
                break;
            }
        }
        reader_cancels.lock().unwrap().closed = true;
    });

    let mut browser = Browser::default();
    let mut stdout = io::stdout().lock();
    for req in requests {
        // Notifications have no id and get no reply.
        let Some(id) = req.get("id").cloned() else {
            continue;
        };
        let key = id.to_string();
        let watched = cancels.clone();
        browser.cancelled = Some(Box::new(move || {
            let cancels = watched.lock().unwrap();
            cancels.closed || cancels.ids.contains(&key)
        }));
        let method = req["method"].as_str().unwrap_or_default();
        let result = match method {
            "initialize" => Ok(json!({
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": { "tools": {} },
                "serverInfo": { "name": "tiller", "version": env!("CARGO_PKG_VERSION") },
                "instructions": INSTRUCTIONS,
            })),
            "ping" => Ok(json!({})),
            "tools/list" => Ok(json!({ "tools": tools(&browser.jev_status()) })),
            "tools/call" => {
                let name = req["params"]["name"].as_str().unwrap_or_default();
                let args = req["params"].get("arguments").cloned().unwrap_or_else(|| json!({}));
                Ok(match browser.call_tool(name, &args) {
                    // A line on how it went first: what the agent reads
                    // before the steps, and what the chat shows of it.
                    Ok(Output::Json(value)) if name == "run_task" => {
                        let text = format!("{}\n{value}", tiller_mcp::jev::summary(&value));
                        json!({ "content": [{ "type": "text", "text": text }] })
                    }
                    Ok(output) => json!({ "content": content(output) }),
                    Err(message) => json!({ "content": [{ "type": "text", "text": message }], "isError": true }),
                })
            }
            _ => Err(json!({ "code": -32601, "message": format!("method not found: {method}") })),
        };
        let reply = match result {
            Ok(result) => json!({ "jsonrpc": "2.0", "id": id, "result": result }),
            Err(error) => json!({ "jsonrpc": "2.0", "id": id, "error": error }),
        };
        writeln!(stdout, "{reply}")?;
        stdout.flush()?;
        cancels.lock().unwrap().ids.remove(&id.to_string());
    }
    Ok(())
}

/// The tools to offer. run_task only with Jev set up in Settings > Jev,
/// and saying so when it can't type.
fn tools(jev: &str) -> Value {
    let tab_id = json!({ "type": "integer", "description": "Tab id from new_tab or list_tabs. Reading tools default to the user's selected tab; tools that change a page need it." });
    let target = json!({
        "ref": { "type": "string", "description": "Element ref from the latest read_page." },
        "selector": { "type": "string", "description": "CSS selector, used when there is no ref." },
    });
    let read = json!({ "type": "boolean", "description": "Also return the page as read_page would, once it has reacted, in `page`. Default false." });
    let with = |extra: Value| {
        let mut props = target.clone();
        props["tab_id"] = tab_id.clone();
        for (k, v) in extra.as_object().unwrap() {
            props[k] = v.clone();
        }
        props
    };
    let mut tools = json!([
        {
            "name": "list_tabs",
            "description": "Lists open tabs with their id, URL, title, loading state, whether the page is loaded, which one is selected and the tab group an agent's tab is in. Tabs that aren't loaded (restored at launch or unloaded to save memory) load when a tool acts on them.",
            "inputSchema": { "type": "object", "properties": {} },
        },
        {
            "name": "new_tab",
            "description": "Opens a new tab behind the user's, in this task's tab group, and waits for the page to load. Tabs its pages open join the group too. Returns the tab's id: pass it as tab_id to every later call.",
            "inputSchema": { "type": "object", "properties": {
                "url": { "type": "string", "description": "URL or search text. Blank page if omitted." },
                "group": { "type": "string", "description": "Tab group to put it in, by name, for a task of its own. Defaults to this chat's group." },
            } },
        },
        {
            "name": "close_tab",
            "description": "Closes a tab behind the user's, such as one new_tab opened. Not the selected tab, which the user closes. The page may still ask the user to confirm leaving.",
            "inputSchema": { "type": "object", "properties": { "tab_id": tab_id }, "required": ["tab_id"] },
        },
        {
            "name": "navigate",
            "description": "Loads a URL, or searches for text, in a tab and waits for the page to load.",
            "inputSchema": { "type": "object", "properties": {
                "url": { "type": "string", "description": "URL or search text." },
                "tab_id": tab_id,
            }, "required": ["url"] },
        },
        {
            "name": "read_page",
            "description": "Returns the page's URL, title, text and a numbered list of its links, buttons and form fields, with their labels, current values, checked or expanded state and a dropdown's options. Pass an element's ref to click, type or select. An element keeps its ref while it stays on the page.",
            "inputSchema": { "type": "object", "properties": {
                "tab_id": tab_id,
                "max_chars": { "type": "integer", "description": "Longest text to return. Default 20000." },
                "viewport": { "type": "boolean", "description": "Only the text and elements visible without scrolling, plus the scroll position. Default false." },
            } },
        },
        {
            "name": "click",
            "description": "Scrolls an element into view and clicks its center with a real mouse event, then waits for any page load it starts.",
            "inputSchema": { "type": "object", "properties": with(json!({ "read": read })) },
        },
        {
            "name": "type",
            "description": "Clicks a form field or editable element and types text into it, replacing what is there unless append is true. Without ref or selector, types into whatever has focus.",
            "inputSchema": { "type": "object", "properties": with(json!({
                "text": { "type": "string" },
                "append": { "type": "boolean", "description": "Keep the field's current text. Default false." },
                "submit": { "type": "boolean", "description": "Press Enter afterwards. Default false." },
                "read": read,
            })), "required": ["text"] },
        },
        {
            "name": "select",
            "description": "Picks an option of a dropdown (<select>) by its value or label, as read_page lists them.",
            "inputSchema": { "type": "object", "properties": with(json!({
                "option": { "type": "string", "description": "The option's value or label." },
                "read": read,
            })), "required": ["option"] },
        },
        {
            "name": "go_back",
            "description": "Goes back one page in a tab's history and waits for the load.",
            "inputSchema": { "type": "object", "properties": { "tab_id": tab_id } },
        },
        {
            "name": "go_forward",
            "description": "Goes forward one page in a tab's history and waits for the load.",
            "inputSchema": { "type": "object", "properties": { "tab_id": tab_id } },
        },
        {
            "name": "reload",
            "description": "Reloads a tab and waits for the load.",
            "inputSchema": { "type": "object", "properties": { "tab_id": tab_id } },
        },
        {
            "name": "find_text",
            "description": "Counts where a text appears in the page's visible text, ignoring case, and returns the first matches with the text around them. Cheaper than read_page to check for a word.",
            "inputSchema": { "type": "object", "properties": {
                "text": { "type": "string" },
                "max_matches": { "type": "integer", "description": "Most matches to return with their context. Default 10." },
                "tab_id": tab_id,
            }, "required": ["text"] },
        },
        {
            "name": "zoom",
            "description": "Zooms a tab's page in or out, or back to actual size, as Cmd+=, Cmd+- and Cmd+0 do; Tiller keeps the zoom per site. Returns the zoom in percent. Without level, only reports it.",
            "inputSchema": { "type": "object", "properties": {
                "level": { "type": "string", "enum": ["in", "out", "reset"] },
                "tab_id": tab_id,
            } },
        },
        {
            "name": "search_history",
            "description": "Searches the user's browsing history in Tiller by URL and title, best matches first, with visit counts and the last visit. Without query, lists the pages visited most recently.",
            "inputSchema": { "type": "object", "properties": {
                "query": { "type": "string" },
                "limit": { "type": "integer", "description": "Most pages to return. Default 25." },
            } },
        },
        {
            "name": "screenshot",
            "description": "Captures the visible part of a tab as a JPEG image.",
            "inputSchema": { "type": "object", "properties": { "tab_id": tab_id } },
        },
        {
            "name": "run_task",
            "description": "Hands a task on the page to TypeSafe's Jev, a fast model that picks each click, field and option itself: getting somewhere, such as opening a result, a story's comments or a page behind a menu, or setting something up, such as filling and submitting a form or setting filters. Prefer it to clicking and typing step by step. Give the whole goal with every value it needs. Works on the visible page, and can't handle frames, file uploads, canvas or pop-up windows. Returns each step taken and a status: done, blocked, out_of_steps, stopped or error. Done is Jev's judgement: check the result with read_page.",
            "inputSchema": { "type": "object", "properties": {
                "goal": { "type": "string", "description": "What to achieve on this page, with every value to enter, such as \"Search one-way flights from Zurich to London on 20 September 2026 for one adult\"." },
                "max_steps": { "type": "integer", "minimum": 1, "maximum": 60, "description": "Most actions to take. Default 30." },
                "tab_id": tab_id,
            }, "required": ["goal"] },
        },
        {
            "name": "list_skills",
            "description": "Lists the skills agents can call with /name: Tiller's skill library, which save_skill can change (editable), and the CLIs' own skills, which are read-only.",
            "inputSchema": { "type": "object", "properties": {} },
        },
        {
            "name": "read_skill",
            "description": "Returns a skill's SKILL.md and the other files in its folder.",
            "inputSchema": { "type": "object", "properties": {
                "name": { "type": "string" },
            }, "required": ["name"] },
        },
        {
            "name": "save_skill",
            "description": "Creates a skill in Tiller's skill library, or updates one there. Agents load it from their next start, and the user calls it with /name. Read an existing skill with read_skill before changing it. Files not given or deleted stay as they are.",
            "inputSchema": { "type": "object", "properties": {
                "name": { "type": "string", "description": "Letters, digits, dots, dashes and underscores. Lowercase with dashes by convention." },
                "content": { "type": "string", "description": "The whole SKILL.md, starting with front matter (---, name, description, ---). Or only its body, when description is given." },
                "description": { "type": "string", "description": "What the skill does and when to use it. Needed only when content has no front matter." },
                "files": { "type": "object", "additionalProperties": { "type": "string" }, "description": "Other files to write, by path inside the skill's folder, such as scripts/run.sh or reference.md." },
                "delete_files": { "type": "array", "items": { "type": "string" }, "description": "Paths inside the skill's folder to delete." },
            }, "required": ["name", "content"] },
        },
        {
            "name": "list_schedules",
            "description": "Lists the prompts Tiller sends by itself on a schedule, each run in a new chat: id, name, prompt, agent, tools, model options, rule, whether it is on, its next run and how its last run went.",
            "inputSchema": { "type": "object", "properties": {} },
        },
        {
            "name": "save_schedule",
            "description": "Creates a scheduled prompt, or changes the one with the given id. It takes effect at once. Each run sends the prompt in a new chat, with no other context, so write it to stand on its own; it may start with /name to call a skill. On a change, fields not given stay as they are. A schedule can't have built-in tools this chat doesn't have.",
            "inputSchema": { "type": "object", "properties": {
                "id": { "type": "string", "description": "The schedule to change, from list_schedules. Omit to create one." },
                "name": { "type": "string", "description": "Short name, shown in Settings, the chat and the notification." },
                "prompt": { "type": "string", "description": "The message each run sends." },
                "rule": {
                    "type": "object",
                    "description": "When it runs, in the Mac's time zone. One of: {\"every_minutes\": 30}; {\"daily\": \"09:00\"}; {\"weekdays\": \"09:00\"}; {\"cron\": \"0 9 * * 1-5\"} (minute, hour, day of month, month, day of week).",
                    "properties": {
                        "every_minutes": { "type": "integer", "minimum": 1 },
                        "daily": { "type": "string", "description": "HH:MM, 24-hour." },
                        "weekdays": { "type": "string", "description": "HH:MM, 24-hour, Monday to Friday." },
                        "cron": { "type": "string" },
                    },
                },
                "agent": { "type": "string", "description": "Which CLI runs it: qodercli, claude, codex, agy, grok, or claude:<id> or codex:<id> for a provider the user added (list_schedules lists them all under agents). Defaults to this chat's." },
                "tools": { "type": "array", "items": { "type": "string", "enum": ["read", "write", "shell"] }, "description": "Built-in tools besides Tiller's: read files, write and edit files, run commands. At most this chat's own. Default none." },
                "model": { "type": "string", "description": "Model id or alias the agent runs, as its CLI's --model takes it. Empty for the CLI's own. Default as in Settings." },
                "effort": { "type": "string", "description": "Thinking effort, such as low, medium or high; the levels depend on the agent. Empty for the CLI's own." },
                "context": { "type": "string", "description": "Context window: \"1m\" for Claude Code (needs a model), or tokens such as \"1000000\" for Qoder CLI. Empty for the CLI's own." },
                "fast": { "type": "boolean", "description": "Fast mode, for Claude Code and Codex models that have it." },
                "enabled": { "type": "boolean", "description": "Whether it runs. Default true for a new one." },
            } },
        },
        {
            "name": "delete_schedule",
            "description": "Removes a scheduled prompt. Chats from its earlier runs stay in history.",
            "inputSchema": { "type": "object", "properties": {
                "id": { "type": "string" },
            }, "required": ["id"] },
        },
        {
            "name": "run_schedule",
            "description": "Runs a scheduled prompt now, in a new chat, whether it is on or off, without moving its next run.",
            "inputSchema": { "type": "object", "properties": {
                "id": { "type": "string" },
            }, "required": ["id"] },
        },
        {
            "name": "eval_js",
            "description": "Runs a JavaScript expression in the page and returns its value as JSON. Promises are awaited.",
            "inputSchema": { "type": "object", "properties": {
                "expression": { "type": "string" },
                "tab_id": tab_id,
            }, "required": ["expression"] },
        },
    ]);
    let list = tools.as_array_mut().unwrap();
    match jev {
        "ready" => {}
        "click_only" => {
            let run_task = list.iter_mut().find(|t| t["name"] == "run_task").unwrap();
            let description = format!("{} It can't type into fields here, since no text model is set up: give it only goals that need no typing.", run_task["description"].as_str().unwrap_or_default());
            run_task["description"] = json!(description);
        }
        _ => list.retain(|t| t["name"] != "run_task"),
    }
    tools
}

fn content(output: Output) -> Value {
    match output {
        Output::Image(data) => json!([{ "type": "image", "data": data, "mimeType": "image/jpeg" }]),
        Output::Json(value) => {
            let text = match value {
                Value::String(s) => s,
                Value::Null => "undefined".into(),
                other => serde_json::to_string(&other).unwrap_or_default(),
            };
            json!([{ "type": "text", "text": text }])
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_tool_brings_a_tab_to_the_front() {
        for jev in ["ready", "click_only", "off"] {
            let tools = tools(jev);
            let list = tools.as_array().unwrap();
            assert!(list.iter().all(|t| t["name"] != "select_tab"), "{jev}");
            let new_tab = list.iter().find(|t| t["name"] == "new_tab").unwrap();
            let properties = new_tab["inputSchema"]["properties"].as_object().unwrap();
            assert!(!properties.contains_key("select") && !properties.contains_key("background"), "{jev}");
        }
    }
}
