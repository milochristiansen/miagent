// MiMail's provider/model/effort pills and selector menu. Selection persists in
// mimail/config.json (frontend default) and the shared session sidecar
// (per-conversation override); models.json stays static.
package main

import "core:fmt"
import "core:strings"
import harness "../src/harness"
import ui "../shared/ui"
import mailconfig "./config"
import agent "./agent"

mail_model_pills :: proc(app: ^Mimail_App) -> []ui.Prompt_Pill {
	pills := make([]ui.Prompt_Pill, 3, context.temp_allocator)
	provider_label := "Choose model"
	model_label := "-"
	effort_value := "default"
	effort_enabled := false
	effort_tip := "Choose a model first"

	if app.agent_harness_ready {
		sel := harness.harness_selection(&app.agent_harness)
		defer {
			delete(sel.provider)
			delete(sel.model)
			delete(sel.effort)
		}
		cat := harness.harness_model_catalog(&app.agent_harness)
		defer harness.model_catalog_destroy(&cat)
		if len(sel.provider) > 0 {
			provider_label = sel.provider
			for pc in cat.providers {
				if pc.id == sel.provider {
					provider_label = pc.label
					break
				}
			}
			model_label = len(sel.model) > 0 ? sel.model : "-"
			for mc in cat.models {
				if mc.provider_id == sel.provider && mc.model_id == sel.model {
					model_label = mc.model_label
					if mc.efforts_known && len(mc.efforts) > 0 {
						effort_enabled = true
						effort_tip = "Change reasoning effort"
					} else if mc.efforts_known {
						effort_tip = "This model does not accept a reasoning effort"
					} else {
						effort_tip = "Reasoning effort levels are unknown for this model"
					}
					break
				}
			}
			if len(sel.effort) > 0 do effort_value = sel.effort
		}
		// Clone before the block's defers destroy the snapshots.
		provider_label = strings.clone(provider_label, context.temp_allocator)
		model_label = strings.clone(model_label, context.temp_allocator)
		effort_value = strings.clone(effort_value, context.temp_allocator)
	} else {
		provider_label = strings.clone(provider_label, context.temp_allocator)
		model_label = strings.clone(model_label, context.temp_allocator)
		effort_value = strings.clone(effort_value, context.temp_allocator)
	}

	pills[0] = ui.Prompt_Pill{
		id = ui.cstr("##mail-pill-provider"),
		prefix = "Provider",
		value = provider_label,
		tooltip = "Change provider",
		enabled = app.agent_harness_ready,
		max_w = 160,
	}
	pills[1] = ui.Prompt_Pill{
		id = ui.cstr("##mail-pill-model"),
		prefix = "Model",
		value = model_label,
		tooltip = "Change model",
		enabled = app.agent_harness_ready && provider_label != "Choose model",
		max_w = 250,
	}
	pills[2] = ui.Prompt_Pill{
		id = ui.cstr("##mail-pill-effort"),
		prefix = "Effort",
		value = effort_value,
		tooltip = effort_tip,
		enabled = effort_enabled,
		max_w = 140,
	}
	return pills[:]
}

mail_set_selection :: proc(app: ^Mimail_App, provider, model, effort: string) -> string {
	if !app.agent_harness_ready do return strings.clone("agent is not ready")
	sel := harness.Selection{
		provider = strings.clone(provider),
		model = strings.clone(model),
		effort = strings.clone(effort),
	}
	defer {
		delete(sel.provider)
		delete(sel.model)
		delete(sel.effort)
	}
	if err := harness.harness_set_selection(&app.agent_harness, sel); err != "" do return err
	eff := harness.harness_selection(&app.agent_harness)
	defer {
		delete(eff.provider)
		delete(eff.model)
		delete(eff.effort)
	}
	if len(eff.provider) == 0 || len(eff.model) == 0 do return strings.clone("no model selected")

	delete(app.mail_config.model.provider)
	delete(app.mail_config.model.model)
	delete(app.mail_config.model.effort)
	app.mail_config.model = mailconfig.Model_Selection{
		provider = strings.clone(eff.provider),
		model = strings.clone(eff.model),
		effort = strings.clone(eff.effort),
	}
	if serr := mailconfig.save(app.mail_config); serr != "" do return serr
	if len(app.agent_session_path) > 0 {
		if serr := agent.session_selection_set(app.agent_session_path, eff.provider, eff.model, eff.effort); serr != "" do return serr
	}
	delete(app.agent_view.model)
	app.agent_view.model = strings.clone(eff.model)
	ctx := harness.harness_context(&app.agent_harness)
	app.agent_view.context_limit = ctx.limit
	return ""
}

mail_auto_provider_id :: proc(cat: ^harness.Model_Catalog, preferred: string) -> string {
	for pc in cat.providers {
		if pc.auto_models && pc.id == preferred do return pc.id
	}
	for pc in cat.providers {
		if pc.auto_models do return pc.id
	}
	return ""
}

draw_mail_model_menu :: proc(app: ^Mimail_App) {
	if app.model_menu_kind == .None do return
	if !app.agent_harness_ready {
		app.model_menu_kind = .None
		return
	}
	kind := app.model_menu_kind
	th := app.th
	cat := harness.harness_model_catalog(&app.agent_harness)
	defer harness.model_catalog_destroy(&cat)
	sel := harness.harness_selection(&app.agent_harness)
	defer {
		delete(sel.provider)
		delete(sel.model)
		delete(sel.effort)
	}

	items := make([dynamic]ui.Pill_Menu_Item, 0, 16, context.temp_allocator)
	model_map := make([dynamic]int, 0, 16, context.temp_allocator)
	effort_map := make([dynamic]string, 0, 8, context.temp_allocator)
	title := ""
	footer := ""
	empty := ""

	switch kind {
	case .Provider:
		title = "Provider"
		for pc in cat.providers {
			meta := "no models"
			if pc.model_count > 0 {
				meta = fmt.tprintf("%d model%s", pc.model_count, pc.model_count == 1 ? "" : "s")
			} else if pc.auto_models {
				meta = "no cached models"
			}
			append(&items, ui.Pill_Menu_Item{
				label = pc.label,
				meta = meta,
				selected = sel.provider == pc.id,
				disabled = pc.model_count == 0,
			})
		}
		if len(items) == 0 do empty = "No providers configured in models.json"
		if auto_id := mail_auto_provider_id(&cat, sel.provider); len(auto_id) > 0 do footer = "Refresh models"
	case .Model:
		title = "Model"
		for mc, i in cat.models {
			if mc.provider_id != sel.provider do continue
			meta := "context unknown"
			if mc.context_max > 0 do meta = fmt.tprintf("%dk context", mc.context_max / 1000)
			append(&items, ui.Pill_Menu_Item{
				label = mc.model_label,
				meta = meta,
				selected = mc.provider_id == sel.provider && mc.model_id == sel.model,
			})
			append(&model_map, i)
		}
		if len(items) == 0 do empty = "No models configured for this provider"
		for pc in cat.providers do if pc.id == sel.provider && pc.auto_models do footer = "Refresh models"
	case .Effort:
		title = "Reasoning effort"
		append(&items, ui.Pill_Menu_Item{
			label = "default",
			meta = "omit the field",
			selected = len(sel.effort) == 0,
		})
		append(&effort_map, "")
		for mc in cat.models {
			if mc.provider_id != sel.provider || mc.model_id != sel.model do continue
			if mc.efforts_known {
				for e in mc.efforts {
					append(&items, ui.Pill_Menu_Item{
						label = e,
						meta = "reasoning effort",
						selected = sel.effort == e,
					})
					append(&effort_map, e)
				}
			}
			break
		}
	case .None:
		return
	}

	res := ui.pill_menu(ui.Pill_Menu_Options{
		id = ui.cstr("##mail-model-menu"),
		block_id = ui.cstr("##mail-model-menu-block"),
		anchor = app.model_menu_anchor,
		title = title,
		items = items[:],
		footer = footer,
		empty_text = empty,
		mouse = app.mouse,
		screen_w = app.width,
		screen_h = app.height,
		font = app.f.ui,
		theme = th,
	}, &app.model_menu_state)

	if res.dismissed || res.chosen >= 0 || res.footer_clicked do app.model_menu_kind = .None
	if res.footer_clicked {
		if pid := mail_auto_provider_id(&cat, sel.provider); len(pid) > 0 {
			_ = harness.harness_refresh_models_async(&app.agent_harness, pid)
		}
		return
	}
	if res.chosen < 0 || res.chosen >= len(items) do return

	next_provider := sel.provider
	next_model := sel.model
	next_effort := sel.effort
	switch kind {
	case .Provider:
		if res.chosen >= len(cat.providers) do return
		pid := cat.providers[res.chosen].id
		next_provider = pid
		next_model = ""
		for mc in cat.models {
			if mc.provider_id == pid {
				next_model = mc.model_id
				break
			}
		}
		if len(next_model) == 0 do return
		next_effort = ""
	case .Model:
		if res.chosen >= len(model_map) do return
		mc := cat.models[model_map[res.chosen]]
		next_provider = mc.provider_id
		next_model = mc.model_id
		if len(next_effort) > 0 {
			ok := false
			if mc.efforts_known {
				for e in mc.efforts do if e == next_effort do ok = true
			} else {
				ok = true
			}
			if !ok do next_effort = ""
		}
	case .Effort:
		if res.chosen >= len(effort_map) do return
		if len(sel.provider) == 0 || len(sel.model) == 0 do return
		next_effort = effort_map[res.chosen]
	case .None:
		return
	}
	if err := mail_set_selection(app, next_provider, next_model, next_effort); err != "" {
		delete(app.agent_note)
		app.agent_note = err
	}
}
