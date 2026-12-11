package harness

import "core:encoding/json"
import "core:strings"
import "core:testing"

test_tool_provider :: proc(config: ^Config, user_data: rawptr) -> (tools: []Tool, warnings: string) {
	_ = config
	if calls := cast(^int)user_data; calls != nil do calls^ += 1
	params, err := json.parse_string(`{"type":"object","properties":{}}`)
	if err != nil do return nil, "test provider could not parse schema"
	tools = make([]Tool, 1)
	tools[0] = Tool{
		name = strings.clone("mail.search"),
		description = strings.clone("Search the local mail store."),
		parameters = params,
		kind = .TGI,
	}
	return tools, "provider warning"
}

@(test)
test_instructions_override :: proc(t: ^testing.T) {
	cfg := Config{instructions = strings.clone("old prompt")}
	defer config_destroy(&cfg)

	apply_instructions_override(&cfg, "mail prompt")
	testing.expect_value(t, cfg.instructions, "mail prompt")

	// An empty override leaves the loaded prompt alone.
	apply_instructions_override(&cfg, "")
	testing.expect_value(t, cfg.instructions, "mail prompt")
}

@(test)
test_disabled_tool_discovery_keeps_internal_tools :: proc(t: ^testing.T) {
	h: Harness
	h.options.tool_discovery = .Disabled
	cfg: Config

	tools, warnings := h_discover_tools(&h, &cfg, nil)
	defer tools_destroy(&tools)
	testing.expect_value(t, warnings, "")
	testing.expect_value(t, len(tools), 2)
	testing.expect_value(t, tools[0].name, RECALL_ATTACHMENT_TOOL)
	testing.expect_value(t, tools[1].name, RECALL_OUTPUT_TOOL)
}

@(test)
test_provided_tool_discovery_merges_internal_tools :: proc(t: ^testing.T) {
	h: Harness
	h.options.tool_discovery = .Provided
	h.options.tool_provider = test_tool_provider
	calls := 0
	h.options.tool_user_data = &calls
	cfg: Config

	tools, warnings := h_discover_tools(&h, &cfg, nil)
	defer tools_destroy(&tools)
	testing.expect_value(t, calls, 1)
	testing.expect_value(t, warnings, "provider warning")
	testing.expect_value(t, len(tools), 3)
	testing.expect_value(t, tools[0].name, "mail.search")
	testing.expect_value(t, tools[1].name, RECALL_ATTACHMENT_TOOL)
	testing.expect_value(t, tools[2].name, RECALL_OUTPUT_TOOL)
}

frontend_test_handler :: proc(h: ^Harness, user_data: rawptr, call_id, arguments: string) -> Tool_Result {
	_ = h
	_ = user_data
	_ = call_id
	return Tool_Result{code = 0, raw_output = strings.clone(arguments)}
}

@(test)
test_frontend_tool_dispatch :: proc(t: ^testing.T) {
	h: Harness
	cfg: Config
	tool := Tool{
		name = strings.clone("mail.program"),
		kind = .Frontend,
		handler = frontend_test_handler,
	}
	defer tool_destroy(&tool)
	res := run_tool(&h, &cfg, &tool, "call-1", `{"program":"return 1"}`)
	defer delete(res.raw_output)
	testing.expect_value(t, res.code, 0)
	testing.expect_value(t, res.raw_output, `{"program":"return 1"}`)
}

@(test)
test_submit_context_is_queued_for_turn :: proc(t: ^testing.T) {
	h: Harness
	h.work = make([dynamic]Work_Item, 0, 1)
	defer {
		for &w in h.work do work_item_destroy(&w)
		delete(h.work)
	}
	testing.expect(t, harness_submit_context(&h, "hello", `{"message_id":7}`))
	if testing.expect_value(t, len(h.work), 1) {
		testing.expect_value(t, h.work[0].prompt, "hello")
		testing.expect_value(t, h.work[0].ctx, `{"message_id":7}`)
	}
}
