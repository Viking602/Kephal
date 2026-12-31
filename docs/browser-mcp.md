# Browser MCP

Kephal's Zig daemon drives the bundled CEF engine over Chromium's DevTools Protocol (CDP). It reads the DOM and the accessibility tree, hit-tests controls, and sends Chromium input events. The browser tools require no Python or Node installation and inject no scripts into the page. A site can still run its own JavaScript.

## Open a page and read it

In the foreground desktop chat, `browser_open` reveals a new tab in the right sidebar before loading the destination. Use `browser_navigate` to stay on the same tab. When you operate a different tab the sidebar follows it. Reading status or taking a snapshot leaves the selection in place. Other conversations and headless jobs can keep running in the background.

If the desktop cannot show a requested tab, the tool returns `BROWSER_NOT_VISIBLE`. Check `browser_status` for existing tabs and ownership before continuing. An interrupted open can leave a blank tab. Reuse it with `browser_navigate` when appropriate. Never replay a batch because one step could not be shown.

Start with `list_tools` for the compact index and workflow. Request only the schemas you need, for example `{"names":["browser_snapshot","browser_fill","browser_click"]}`. Pass one of the examples below to `call_tool`. Substitute a real URL, the returned tab ID and the actual refs.

```json
{"name":"browser_open","args":{"url":"https://example.org/","observe":{"links":true}}}
```

The reply includes `tab_id`. A successful observation contains `observation.snapshot`. Use `browser_status` for UTC time, session tabs, pending dialogs, permission prompts, file pickers, downloads and blocked popups. A tab belongs to a Kephal thread. Tabs can share website state in the same browser profile.

```json
{"name":"browser_snapshot","args":{"tab_id":1,"selector":"main","role":"button","name":"Create app","bounds":true}}
```

- `role` and `name` match controls exactly. `query` matches a substring of a label or rendered text run, ignoring ASCII case. `links` includes web links, which can be relative. `values` requests current field values. Passwords and other recognized sensitive fields are omitted. Page text, labels, links and screenshots may still contain personal information.
- `selector` scopes the snapshot to the first matching CSS subtree in the main document. `scope_ref` scopes it to an existing ref. Use `browser_frames` and `frame_id` to inspect a child frame available to the same CDP target. A separately hosted renderer may be unavailable.
- `bounds` returns viewport CSS rectangles. `viewport_only` restricts the result to visible viewport intersections. A rectangle alone does not guarantee that a control can receive a click.
- Before comparing results, check the sort order and every filter. Use `active_only:true` with `text_limit:0` in `browser_snapshot` or `observe` to list refs reporting a true `checked`, `pressed` or `selected` state. The filter applies to controls. Mixed states are excluded. For custom widgets without accessible state, confirm the visible selection or applied filter summary.
- The default limits are 100 refs and 6,000 bytes of text. The maxima are 1,000 refs and 20,000 bytes. Use `limit:0` for text only or `text_limit:0` for controls only. A separate serialized size budget can shorten either list. Follow `next_offset` for controls and `next_text_offset` for UTF-8 text, keeping all filters unchanged. Use the supplied offsets even for multibyte text.
- A single CDP response has a 32 MiB limit. If one tree is unavailable, a snapshot can include `partial` explaining which data is missing. A DOM-only projection uses approximate labels. An accessibility-only projection omits layout and field values.
- Refs are opaque and scoped to a tab and document. They can be reused across paginated snapshots. Refresh after navigation, node replacement or `REF_NOT_FOUND`.

To keep a source page open while following a link, supply its tab and link ref to `browser_open`. Kephal resolves the destination in the source document and opens it in a separate tab. HTML anchors with another accessibility role such as `menuitem` or `tab` work too. When a link is missing from a role-filtered snapshot, try its name without the role filter. Use a click for a site-specific handler. After a new-window action, check `browser_status` for an opener ID or `last_blocked_popup_url`. Kephal never automatically opens a blocked destination.

```json
{"name":"browser_open","args":{"tab_id":1,"ref":"e21","observe":{}}}
```

Use `browser_navigate` with a URL or one of the actions `back`, `forward`, `reload` or `stop`. Use `browser_close` when the user no longer needs the tab.

After an unexpected engine disconnect, `browser_status` can report `needs_reload:true` on background automation tabs. A snapshot cannot recover unsaved edits. If a new load is appropriate, use `browser_navigate` with `action:"reload"` or a fresh web URL, then read new refs. Opening another page keeps these tabs dormant. A page shown in the desktop can also resume when it becomes visible. Never reload a one-attempt flow without first assessing the effect.

## Hand the browser to a person

For a sign-in, MFA, verification or another manual step, use one blocking call. Write a short instruction in the user's language, up to 256 characters on one line. Keep passwords and codes on the site.

```json
{"name":"browser_handoff","args":{"tab_id":7,"reason":"Please sign in on this page. Return control when you are ready."}}
```

The current conversation's browser pane opens on tab 7. The user controls **all tabs in that conversation** and can switch tabs, navigate or open a login window. A request in another conversation never switches the desktop away from the current conversation. Other sessions remain independent.

While the user is working, the original MCP call stays open. It combines the behavior of ego's `handOff()` and `waitForControl()`. A URL change, a successful login, closing one tab or a timer cannot release it. The user selects a page and clicks **Return to agent** (**交还给 Agent**) in the floating control bar near the bottom of the browser pane. That selection determines the returned `tab_id`, equivalent to `userPage()`.

The bar shows the conversation title and who has control. Drag the handle to move it away from a page control. Hover over the title or click it to read the instruction again. During a running task the user can choose **Take over** (**接管**) to pause browser access again.

```json
{"ok":true,"tool":"browser_handoff","ownership":"agent","control_returned":true,"tab_id":9,"next":"browser_snapshot"}
```

Take a fresh `browser_snapshot` of tab 9. All earlier refs for this session expire even if the page stayed on the same document. Check that the manual step succeeded before continuing.

### Interruptions

- **End task** (**终止任务**) ends only the browser task. The tabs stay open for the user. A pending wait, an interrupted action or the next browser call reports `BROWSER_TASK_STOPPED` with `retryable: false` and `next: "continue_without_browser"`. Stop using the browser immediately. Do not retry, wait for control or use another tool to resume browsing. Continue the conversation and any other work. A later run in the same conversation can use the browser again.
- `browser_status` returns `state.ownership:"user"` with an empty tab list during handoff. Tab contents, titles, URLs and prompts are withheld. Other browser actions, including screenshots, fail with `USER_IN_CONTROL`. The browser MCP has no command to take control back. Do not use desktop tools to return it for the user.
- After an interrupted call, use `{"name":"browser_wait_for_control","args":{}}` in the same session. This waits for the original handoff or recovers the page the user already returned. A second simultaneous wait on one bridge fails with `HANDOFF_WAIT_ACTIVE`.
- Cancellation or losing the MCP connection ends the wait on that client. The user keeps control. Closing the last tab ends an active wait with `HANDOFF_ENDED`. If there is no remaining transfer, a new wait reports `NO_HANDOFF`. Stop and check the session before proceeding.
- Pinned tabs restored after a daemon restart retain the human lock with a fresh desktop request ID. The original instruction is kept in memory only. Ordinary unpinned tabs end with the daemon.
- The bridge sends MCP progress when the client supplies a progress token. Human waits use a dedicated worker outside the page-action timeout. A client may still impose its own limit. Reattach after interruption instead of requesting a second handoff.

## Enter and verify data

```json
{"name":"browser_fill","args":{"tab_id":1,"ref":"e10","text":"Kephal","observe":{"values":true}}}
```

| Tool | Behavior |
| --- | --- |
| `browser_inspect` | Read a ref or focused field. Inspect live values, checked state and native options. Filter long option lists with `query`, then reuse the original zero-based `index`. |
| `browser_focus` | Focus the given control and verify focus. |
| `browser_fill` | Replace the field contents. Empty text clears the field. Check `matched` and the returned value, especially for masked or formatted inputs. |
| `browser_type` | Insert text at the caret. Both text tools can use the focused field and support `submit:true` for one Enter key. |
| `browser_check` | Set a checkbox, switch or toggle button with an explicit `pressed` state to `checked:true` or `false`. Radios can only be set to true. An already satisfied control receives no click. |
| `browser_select` | Choose a native option by exact `label`, `value` or `index`. For ambiguous labels use the value or index. Custom menus require clicks. If a single-select is rebuilt, read back the selection only for a unique matching control with unchanged options in the same main frame at the same URL. Input is sent once. Take a fresh snapshot for the new ref. |
| `browser_press` | Press a key or chord such as `Enter`, `ArrowRight`, `Shift+Tab` or `ControlOrMeta+A`. System clipboard shortcuts are blocked. |

For a native multi-select, `browser_inspect` returns `multiple:true`, `selected_count` and the live `selected` flag on each returned option. The default `mode:"replace"` selects only the requested option. Use `mode:"add"` or `mode:"remove"` to preserve the others. Selection waits up to `timeout_ms` for the requested option to be available on the same control. These actions check the whole selection and skip input when the desired state is already present. Use multiple steps in a batch to choose several items.

For autocompletes that listen for individual key events, pass a positive `interval_ms` to `browser_fill` or `browser_type`. By default the browser inserts the entire text at once. With an interval the browser sends printable ASCII keys and inserts other Unicode characters one at a time. The limit is 256 characters, 1,000 ms per interval and a 40-second delay budget. Use the default for multiline content. A focus change interrupts the sequence. Check the field and select the intended suggestion before continuing.

```json
{"name":"browser_fill","args":{"tab_id":1,"ref":"e10","text":"airport","interval_ms":65,"observe":{"role":"option","text_limit":0,"limit":8,"delay_ms":500}}}
```

`browser_press` also accepts a `keys` list of up to 64 keys. `repeat` repeats the list up to 32 times with a combined limit of 256 key presses. `interval_ms` may be up to 1,000 with a total delay budget of 40 seconds. Use `stop_when` to check for an exact accessible name and optional role before and between keys. Inspect `pressed` and `stopped`.

```json
{"name":"browser_press","args":{"tab_id":1,"keys":["ArrowRight","ArrowDown"],"repeat":4,"interval_ms":100,"stop_when":{"name":"Finished"},"observe":{}}}
```

## Pointer input and visual inspection

`browser_click` and `browser_hover` accept a ref or an explicit `x,y` pair. A ref click scrolls into view and checks the enabled state, location and hit target before and after hover. A button can be hit through its own generated CSS icon. A sticky overlay can trigger a second positioning attempt before any press. A permanently obscured or disabled target returns an error. Use `count:2` for a double click, or `button` to select the left, middle or right button.

For an authorized action with a short enable window, call `browser_click` on the disabled ref with `timeout_ms` up to 45,000. The same call waits for that control and dispatches one click on readiness. A separate `browser_wait` followed by a new model turn can miss the window. Confirm the outcome with `observe` before taking any further action. Stop after one attempt when the user requests it.

`browser_scroll` with a ref alone brings a control into view. Add `delta_x` or `delta_y` for a wheel event at a ref, point or the viewport center. `browser_drag` takes a start ref or point, an end `to_ref` or `to_x,to_y`, and optionally 1–60 movement steps.

For a canvas or visual layout, `browser_screenshot` returns an MCP PNG image and viewport dimensions. Use viewport CSS coordinates measured from the top left. The browser normalizes the clip for display scale. If a viewer resizes the PNG, scale coordinates by the ratio of the reported CSS dimensions to the displayed dimensions. Coordinate actions skip ref checks.

## Compose actions and handle errors

```json
{"name":"browser_batch","args":{"tab_id":1,"steps":[{"action":"fill","ref":"e10","text":"Kephal"},{"action":"check","ref":"e11","checked":true},{"action":"click","ref":"e21","expect":{"role":"heading","name":"App created"},"timeout_ms":5000}],"observe":{"selector":"main"}}}
```

A batch accepts 1–64 ordered steps on one tab. Each step uses the action name without the `browser_` prefix. Argument validation runs before input. Runtime checks occur as each step executes. The first failure stops the batch and returns `completed`, one-based `failed_step`, the error, and receipts for preceding steps. A successful `stop_when` also ends the batch early. Earlier steps stay applied.

Use `observe:{}` at the top level of an action, batch, open or navigation for a compact snapshot. Filter by `selector`, `query`, exact `role` or exact `name`. Set `limit` for controls (0–100) and `text_limit` for text (0–6,000 bytes). The compact defaults are 40 controls and 3,000 bytes. `links`, `values` and `viewport_only` also work. Use `observe:{"screenshot":true,"delay_ms":200}` to inspect a visual result after motion settles. Delay is limited to 3,000 ms. If observation fails, the original action receipt remains valid and `observation.errorCode` describes the read failure. An obscured target, interrupted key sequence or failed postcondition can also return the requested observation alongside `ok:false`. Check the error and the `completed` count in a batch before deciding how to continue.

Use `browser_wait` with an exact name and role, a ref or a CSS `selector`. A selector checks the first match in the main frame. Supported states are `visible`, `enabled` and `hidden`. A missing selector match counts as hidden. Use `url_contains` alone or alongside a target. It includes the fragment and can match while resources are still loading. With only `delay_ms` (1 to 10,000), the tool returns after the requested pause even if resources are still loading. With a condition it pauses before checking. Omit the delay and all conditions to wait for the page to finish loading. For browser events use `event` alone with `dialog`, `file_picker`, `popup`, `download` or `download_complete`. Existing matches count. Check status for the relevant ID or filename.

Input readiness and result checks default to 2 seconds per phase. Use `timeout_ms` from 0 to 45,000. Zero performs a single check. A page action shares a 50-second deadline across its steps. Browser MCP keeps calls on the same tab ordered and uses up to six workers for independent tabs. Status, discovery and human waits use separate queues. The daemon serializes tab actions and permits one independent screenshot during a timed action.

| Result | Meaning |
| --- | --- |
| `dispatched:true`, `verified:false` | Input was sent. Final page state is unconfirmed. |
| `verified:true` | The tool observed its requested condition. |
| `VALUE_MISMATCH`, `SUBMIT_SKIPPED` | Verify the field and focus before continuing. Enter was withheld. |
| `POSTCONDITION_NOT_MET`, `SEQUENCE_INTERRUPTED` | Input may already have changed the page. Inspect the result and remaining steps. |
| `ENGINE_INTERRUPTED`, `TAB_NEEDS_RELOAD` | A renderer was lost. Check status, assess the effect of a new page load and discard old refs. |
| `ACTION_OUTCOME_UNKNOWN` | The reply was lost or dispatch was interrupted. Inspect the page before deciding whether another action is appropriate. |

Never replay a batch or a submission just because a later check failed.

## Read tables and public datasets

```json
{"name":"browser_extract","args":{"tab_id":1,"selector":"table tr","query":"Engineering","cells":true,"labels":true,"links":true,"limit":20}}
```

`browser_extract` returns the rendered text of each matching CSS row. These optional fields help with structured pages.

| Option | Result |
|---|---|
| `cells:true` | `cells` holds up to 64 displayed HTML or ARIA table cells per row in document order. Empty cells keep their position. Spanning cells appear once. |
| `labels:true` | `labels` lists up to 32 distinct labels from rendered elements, including image alternatives, accessible names such as star ratings, and titles. The tool skips hidden subtrees and private input text. |
| `links:true` | `href` and `link_ref` identify the first supported rendered anchor. Pass the source `tab_id` and the returned `link_ref` as `ref` to `browser_open`. Refresh after navigation. |

A row marked `truncated` may have incomplete text, labels or cells. Narrow the selector or raise `text_limit` before relying on its column count. `query` searches rendered text runs, included links and requested labels while retaining surrounding cells. It can scan up to 4,096 CSS matches per page. Offsets and `total_matches` refer to the original CSS selection. Follow `next_offset` even when an intervening page has no visible matches.

```json
{"name":"browser_read_data","args":{"tab_id":1,"ref":"e45","origin":"https://data.example.org","query":"Engineering","limit":10}}
```

For public UTF-8 text, CSV, TSV, JSON or JSON Lines, pass a visible link ref from the source page. Cross-origin links require the exact destination origin. The daemon streams an anonymous GET with no profile cookies or redirects. It checks the URL extension and response type. Filtering is by physical line, with a zero-based offset and one-based returned line numbers. Quoted multiline CSV fields can occupy several lines. Files are limited to 80 MiB, physical lines to 512 KiB, and the returned rows share an 11,500-byte budget. A matching line must fit that budget. The transfer can stop once enough rows have arrived.

## Dialogs and files

When `DIALOG_OPEN` interrupts an action, the page may already have received the input. Read `pending_dialog` from `browser_status` and handle the prompt before continuing. Do not replay the action. Use `browser_dialog` with the current dialog ID, `accept`, and optionally prompt `text`. For a file picker, use `kind:"file_picker"` and `accept:false` to cancel.

Use `browser_attachments` to list managed files for the active request. Attach files only when authorized for the destination. A site can send a selected file immediately. `browser_upload` accepts an attachment ID, tab ID and exact HTTP(S) origin. Its selector must identify one enabled file input in the main document and defaults to `input[type=file]`. If a picker is open, supply its `picker_id` to dismiss it before the verified input receives the file. Host paths, directory inputs and other requests' attachments are unavailable. Verify the site's response separately.

```json
{"name":"browser_upload","args":{"tab_id":1,"origin":"https://example.org","attachment_id":"example","selector":"input[type=file]"}}
```

Downloads use the configured browser download directory. `browser_status` provides names, IDs, byte counts and states for the session's open tabs. Local destination paths stay in the desktop interface.

## Run the tests

From `daemon/` with the [pinned Zig toolchain](../.zigversion), point the opt-in integration tests at the bundled engine executable.

```sh
zig build test -Dtest-filter=browser -Dtest-browser-engine=/absolute/path/to/kephal-browser-engine --test-timeout 90s --summary all
```

The tests use temporary profiles and loopback sites. They cover script-free forms, a 5,001-control page, long native lists, delayed options, multi-selection, engine disconnects, navigation, frames, hit testing, batched input, dialog and file handling, and table pagination. Omit `-Dtest-filter=browser` for the complete daemon suite. Without `-Dtest-browser-engine` the CEF integration tests skip.
