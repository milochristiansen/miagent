// MiAgent's provider/model/effort pills and selector menu.
package main

import "core:fmt"
import "core:strings"
import "harness"

// model_pills_for_tab builds the three composer pills from the tab's harness.
model_pills_for_tab :: proc(t: ^Conversation_Tab) -> []Prompt_Pill {
	pills := make([]Prompt_Pill, 3, context.temp_allocator)
	provider_label := "Choose model"
	model_label := "-"
	effort_value := "default"
	effort_enabled := false
	effort_tip := "Choose a model first"

	sel := harness.harness_selection(&t.harness)
	defer {
		delete(sel.provider)
		delete(sel.model)
		delete(sel.effort)
	}
	cat := harness.harness_model_catalog(&t.harness)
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

	// The catalog and selection snapshots are destroyed on return; keep the
	// displayed strings alive for the frame.
	provider_label = strings.clone(provider_label, context.temp_allocator)
	model_label = strings.clone(model_label, context.temp_allocator)
	effort_value = strings.clone(effort_value, context.temp_allocator)

	pills[0] = Prompt_Pill{
		id = cstr("##pill-provider"),
		prefix = "Provider",
		value = provider_label,
		tooltip = "Change provider",
		enabled = len(cat.providers) > 0,
		max_w = 160,
	}
	pills[1] = Prompt_Pill{
		id = cstr("##pill-model"),
		prefix = "Model",
		value = model_label,
		tooltip = "Change model",
		enabled = len(sel.provider) > 0,
		max_w = 250,
	}
	pills[2] = Prompt_Pill{
		id = cstr("##pill-effort"),
		prefix = "Effort",
		value = effort_value,
		tooltip = effort_tip,
		enabled = effort_enabled,
		max_w = 140,
	}
	return pills[:]
}

model_auto_provider_id :: proc(cat: ^harness.Model_Catalog, preferred: string) -> string {
	for pc in cat.providers {
		if pc.auto_models && pc.id == preferred do return pc.id
	}
	for pc in cat.providers {
		if pc.auto_models do return pc.id
	}
	return ""
}

draw_model_menu :: proc(app: ^App) {
	if app.model_menu_kind == .None do return
	th := app.th
	t := app_active_tab(app)
	p := app_active_project(app)
	if t == nil || p == nil || !t.harness_ready {
		app.model_menu_kind = .None
		return
	}
	kind := app.model_menu_kind

	cat := harness.harness_model_catalog(&t.harness)
	defer harness.model_catalog_destroy(&cat)
	sel := harness.harness_selection(&t.harness)
	defer {
		delete(sel.provider)
		delete(sel.model)
		delete(sel.effort)
	}

	items := make([dynamic]Pill_Menu_Item, 0, 16, context.temp_allocator)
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
			append(&items, Pill_Menu_Item{
				label = pc.label,
				meta = meta,
				selected = sel.provider == pc.id,
				disabled = pc.model_count == 0,
			})
		}
		if len(items) == 0 do empty = "No providers configured in models.json"
		if auto_id := model_auto_provider_id(&cat, sel.provider); len(auto_id) > 0 do footer = "Refresh models"
	case .Model:
		title = "Model"
		for mc, i in cat.models {
			if mc.provider_id != sel.provider do continue
			meta := "context unknown"
			if mc.context_max > 0 do meta = fmt.tprintf("%dk context", mc.context_max / 1000)
			append(&items, Pill_Menu_Item{
				label = mc.model_label,
				meta = meta,
				selected = mc.provider_id == sel.provider && mc.model_id == sel.model,
			})
			append(&model_map, i)
		}
		if len(items) == 0 do empty = "No models configured for this provider"
		for pc in cat.providers {
			if pc.id == sel.provider && pc.auto_models do footer = "Refresh models"
		}
	case .Effort:
		title = "Reasoning effort"
		append(&items, Pill_Menu_Item{
			label = "default",
			meta = "omit the field",
			selected = len(sel.effort) == 0,
		})
		append(&effort_map, "")
		for mc in cat.models {
			if mc.provider_id != sel.provider || mc.model_id != sel.model do continue
			if mc.efforts_known {
				for e in mc.efforts {
					append(&items, Pill_Menu_Item{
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

	res := pill_menu(Pill_Menu_Options{
		id = cstr("##model-menu"),
		block_id = cstr("##model-menu-block"),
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

	if res.dismissed || res.chosen >= 0 || res.footer_clicked {
		app.model_menu_kind = .None
	}
	if res.footer_clicked {
		if pid := model_auto_provider_id(&cat, sel.provider); len(pid) > 0 {
			_ = harness.harness_refresh_models_async(&t.harness, pid)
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
	if err := app_tab_set_selection(app, p, t, next_provider, next_model, next_effort); err != "" {
		view_add_note(&t.view, err)
		delete(err)
	}
}
