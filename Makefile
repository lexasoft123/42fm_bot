-include .env
export

BACKUP_KEEP ?= 5

.PHONY: test test-engine-parity deploy backup

TEST_FILES := \
	test/song_search_test.rb \
	test/agent_test.rb \
	test/harness_test.rb \
	test/agent_v2_harness_context_test.rb \
	test/agent_v2_test.rb \
	test/agent_factual_grounding_test.rb \
	test/bot_state_tool_test.rb \
	test/task_status_tool_test.rb \
	test/image_job_status_test.rb \
	test/task_cancellation_test.rb \
	test/image_failure_atomicity_test.rb \
	test/production_errors_test.rb \
	test/listen_supervisor_test.rb \
	test/proxy_boot_test.rb \
	test/service_http_test.rb \
	test/api_usage_test.rb \
	test/gpt_master_test.rb \
	test/agent_model_canary_test.rb \
	test/model_settings_test.rb \
	test/cost_report_test.rb \
	test/e2e_telemetry_test.rb \
	test/scratchpad_test.rb \
	test/chat_test.rb \
	test/agent_event_test.rb \
	test/cron_scheduler_test.rb \
	test/suno_handler_chain_test.rb \
	test/suno_arrangement_test.rb \
	test/suno_client_test.rb \
	test/attached_audio_test.rb \
	test/telegram_file_test.rb \
	test/suno_cover_art_handler_test.rb \
	test/cover_art_tool_test.rb \
	test/admin_menu_test.rb \
	test/bot_dispatcher_test.rb \
	test/telegram_interaction_routing_test.rb \
	test/telegram_turn_commands_test.rb \
	test/rate_limiter_test.rb \
	test/model_provider_client_test.rb \
	test/image_prompt_templates_test.rb \
	test/image_gen_adapter_test.rb \
	test/image_gen_poll_error_test.rb \
	test/image_gen_catalog_test.rb \
	test/video_gen_handler_test.rb \
	test/generate_video_tool_test.rb \
	test/generate_image_tool_test.rb \
	test/hindsight_skills_test.rb \
	test/knowledge_base_test.rb \
	test/embedding_cache_test.rb \
	test/knowledge_review_test.rb \
	test/knowledge_cluster_test.rb \
	test/knowledge_subjects_test.rb \
	test/chat_history_window_test.rb \
	test/chat_context_serialize_test.rb \
	test/convert_to_wav_tool_test.rb \
	test/cover_audio_tool_test.rb \
	test/suno_language_policy_test.rb \
	test/compose_song_tool_test.rb \
	test/suno_wav_convert_handler_test.rb \
	test/separate_vocals_tool_test.rb \
	test/suno_separate_vocals_handler_test.rb \
	test/pending_audio_request_test.rb \
	test/gogolmogol_test.rb \
	test/google_search_tool_test.rb \
	test/web_search_provider_test.rb \
	test/web_search_research_test.rb \
	test/web_search_handler_test.rb \
	test/radio_degradation_test.rb \
	test/view_image_test.rb \
	test/message_test.rb \
	test/rules_tool_test.rb \
	test/award_tool_test.rb \
	test/quote_command_test.rb \
	test/chat_wrapped_test.rb \
	test/access_request_test.rb \
	test/telegram_rich_client_test.rb \
	test/message_sender_rich_test.rb \
	test/agent_v2_harness_entry_test.rb \
	test/gpt_chat_test.rb \
	test/production_agent_quality_eval_test.rb

test:
	@for f in $(TEST_FILES); do \
		echo ""; \
		echo "===== $$f ====="; \
		bundle exec ruby $$f || exit $$?; \
	done
	@$(MAKE) test-engine-parity

test-engine-parity:
	@for f in test/agent_test.rb test/view_image_test.rb test/production_errors_test.rb test/e2e_telemetry_test.rb; do \
		echo "===== V2 $$f ====="; \
		TEST_AGENT_ENGINE=v2 bundle exec ruby $$f || exit $$?; \
	done
	@BOT_QUALITY_EVAL_FIXTURES=agent TEST_AGENT_ENGINE=v2 bundle exec ruby test/production_agent_quality_eval_test.rb \
		--name '/^test_(quality_|parallel_web_and_recall_answer_together|parallel_page_reads_overlap_and_deliver_one_telegram_reply)/'

deploy:
	ssh $(DEPLOY_HOST) 'cd ~/bot && git pull && docker compose up -d --build'

# Hot-snapshot prod db/bot.db and prune older backups, keeping the most recent
# BACKUP_KEEP (default 5). Override with: `make backup BACKUP_KEEP=10`.
# Backup logic lives in bin/backup.sh; this target just ships it over ssh.
backup:
	@ssh $(DEPLOY_HOST) bash -exs -- $(BACKUP_KEEP) < bin/backup.sh
