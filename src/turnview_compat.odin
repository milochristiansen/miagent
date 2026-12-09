// Compatibility aliases for the shared turnview package.
//
// MiAgent keeps the historical unqualified view names; MiMail imports the
// shared package directly.
package main

import turnview "../shared/turnview"

conversation_poll :: turnview.conversation_poll
Conversation_Poll_Result :: turnview.Conversation_Poll_Result
conversation_reload :: turnview.conversation_reload
Conversation_View :: turnview.Conversation_View
format_count :: turnview.format_count
pretty_args :: turnview.pretty_args
strip_ansi :: turnview.strip_ansi
TGI_Env :: turnview.TGI_Env
view_add_error :: turnview.view_add_error
view_add_note :: turnview.view_add_note
view_add_user :: turnview.view_add_user
view_add_user_meta :: turnview.view_add_user_meta
view_append :: turnview.view_append
view_append_to :: turnview.view_append_to
view_apply_event :: turnview.view_apply_event
view_arm_reflow_anchor :: turnview.view_arm_reflow_anchor
view_clear_messages :: turnview.view_clear_messages
view_copy_all :: turnview.view_copy_all
view_destroy :: turnview.view_destroy
view_discard_reasoning :: turnview.view_discard_reasoning
view_find_tool :: turnview.view_find_tool
view_init :: turnview.view_init
View_Kind :: turnview.View_Kind
view_load_history :: turnview.view_load_history
View_Message :: turnview.View_Message
view_message_destroy :: turnview.view_message_destroy
view_set_assistant_text :: turnview.view_set_assistant_text
View_Status :: turnview.View_Status
Turn_Render_Context :: turnview.Render_Context
draw_turn_message :: turnview.draw_message
