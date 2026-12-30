#pragma once
#include <stdbool.h>
#include <stdint.h>
// Every char* returned is a UTF-8 JSON envelope {"ok":…} | {"error":"…"} (except tl_fx_api_url)
// and must be released with tl_string_free.
char *tl_fx_api_url(const char *url);
void tl_set_language(const char *tag);
void tl_set_app_name(const char *name);
bool tl_open(const char *dir);
char *tl_thumbnail_items(void);
char *tl_feed(const char *request_json);
char *tl_feed_packed(const char *request_json);
char *tl_import_legacy_dir(const char *dir);
char *tl_import_pack_sealed(const char *path, const char *folder, const char *password);
char *tl_pack_lock(const char *path, const char *password);
char *tl_export_media(const char *args_json);
char *tl_parse_bookmarks(const char *path);
char *tl_download_start(const char *request_json);
char *tl_download_status(void);
char *tl_post_links(const char *text);
char *tl_activity(void);
char *tl_outbox(void);
char *tl_outbox_ask(const char *json);
void tl_download_cancel(void);
void tl_set_cookies(const char *auth_token, const char *ct0);
char *tl_tag(const char *media_id, const char *label, uint8_t origin);
char *tl_untag(const char *media_id, const char *label);
char *tl_all_tags(void);
char *tl_stats(void);
char *tl_storage_usage(const char *extra_json);
char *tl_storage_group(const char *key, const char *extra_json);
char *tl_storage_clear(const char *keys_json, const char *extra_json);
char *tl_report_thumbnail_failed(const char *media_id);
char *tl_db_snapshot(const char *out_path);
char *tl_share_stage(const char *dir, const char *urls_json, const char *route);
char *tl_share_pack(const char *dir, const char *out_path);
char *tl_share_take_in(const char *dir);
char *tl_model_catalog(const char *format);
char *tl_model_source(void);
char *tl_set_model_source(const char *name);
char *tl_hub_device(void);
char *tl_hub_search(const char *json);
char *tl_hub_repo(const char *format, const char *repo);
char *tl_hub_install(const char *json);
char *tl_secret_key(void);
char *tl_secret_seal(const char *key, const char *text);
char *tl_secret_open(const char *key, const char *blob);
char *tl_update_check(const char *query_json);
char *tl_update_download(const char *info_json, const char *dir);
char *tl_update_progress(void);
char *tl_update_tidy(const char *dir);
char *tl_wipe(bool include_models);
void tl_string_free(char *s);
char *tl_sync_new_account(void);
char *tl_sync_start(const char *account_key_hex, const char *device_name);
char *tl_sync_status(void);
char *tl_sync_restart_listener(void);
char *tl_sync_pair_begin(void);
void tl_sync_pair_cancel(void);
char *tl_sync_join(const char *host, uint16_t port, const char *code);
char *tl_sync_with(const char *host, uint16_t port);
void tl_sync_reset(void);
/* Of a JSON array of media ids, those whose original is on other devices (fetch before exporting). */
char *tl_originals_away(const char *ids_json);
char *tl_offload_status(void);
char *tl_offload_switch(bool on);
char *tl_offload_set_policy(const char *policy_json);
char *tl_offload_run(void);
char *tl_media_ensure(const char *media_id);
char *tl_media_ensure_status(const char *media_id);
void tl_media_ensure_cancel(const char *media_id);
void tl_media_hold(const char *media_id, bool held);
char *tl_media_used(const char *media_id);
char *tl_media_view_path(const char *media_id);
char *tl_store_poster(const char *media_id, const char *picture_path);
char *tl_set_models_dir(const char *dir);
char *tl_model_status(void);
void tl_model_cancel(void);
char *tl_models_installed(void);
char *tl_models_interrupted(void);
char *tl_model_delete(const char *id);
char *tl_ai_pending(int64_t limit);
char *tl_ai_failures(void);
char *tl_ai_failures_clear(void);
char *tl_setting(const char *key);
char *tl_set_setting(const char *key, const char *value);
char *tl_ai_counts(void);
char *tl_epoch(void);
char *tl_ai_apply(const char *json);
char *tl_sync_peer_models(const char *host, uint16_t port);
char *tl_sync_pull_model(const char *host, uint16_t port, const char *id, const char *label, uint64_t total);
char *tl_trash(const char *json);
char *tl_trash_restore(const char *json);
char *tl_trash_purge(const char *json);
char *tl_trash_empty(void);
char *tl_trash_list(void);
char *tl_trash_keep_days(void);
char *tl_set_trash_keep_days(uint32_t days);
char *tl_trash_expire(void);
char *tl_report_bad(const char *media_id);
char *tl_repair(const char *media_id);
char *tl_import_status(void);
char *tl_import_reports(void);
char *tl_import_report(const char *path);
/* A report's duplicates with the library's media of the same content (item null: no longer live). */
char *tl_import_duplicates(const char *report);
char *tl_import_export_issues(const char *report, const char *out_zip);
char *tl_rename_tag(const char *from, const char *to);
char *tl_media_tags(const char *media_id);
char *tl_folders(void);
char *tl_delete_tag(const char *label);
char *tl_remove_ai_tags(void);
char *tl_folder_overview(void);
char *tl_media_folders(const char *media_id);
char *tl_create_folder(const char *name);
char *tl_delete_folder(const char *name);
char *tl_rename_folder(const char *json);
char *tl_folder_add(const char *json);
char *tl_folder_remove(const char *json);
char *tl_import_loose_zip(const char *path, const char *folder);
char *tl_export_backup(const char *out_path);
char *tl_export_backup_sealed(const char *out_path, const char *password);
void tl_record(const char *level, const char *area, const char *message);
char *tl_diagnostics_preview(const char *app_info_json);
char *tl_export_diagnostics(const char *out_path, const char *app_info_json);
char *tl_tag_to_folder(const char *json);
char *tl_check_cookies(const char *auth_token, const char *ct0);
char *tl_cookies_list(void);
char *tl_cookie_save(const char *account_json);
char *tl_cookie_delete(const char *id);
char *tl_export_status(void);
char *tl_export_cancel(void);
char *tl_import_loose_dir(const char *json);
char *tl_delete_import_reports(const char *json);

char *tl_post_scope(const char *post);
char *tl_bin_snapshot(void);
char *tl_action(const char *json);
char *tl_action_undo(const char *json);

char *tl_download_stop(bool pause);
char *tl_download_resume(const char *json);
char *tl_download_failures(void);
char *tl_download_retry(const char *json);
char *tl_download_forget(const char *json);

bool tl_media_sizes_filling(void);
// The mascot (core/src/pet.rs): tick writes x, y, w, h, ARGB per rectangle; returns the count.
typedef struct TlPet TlPet;
TlPet *tl_pet_new(uint64_t seed);
void tl_pet_free(TlPet *p);
void tl_pet_set_bounds(TlPet *p, double width, double height, double margin_right, double margin_bottom);
void tl_pet_pointer(TlPet *p, double x, double y);
void tl_pet_pointer_gone(TlPet *p);
bool tl_pet_hit(TlPet *p, double x, double y);
bool tl_pet_tap(TlPet *p, double x, double y);
uint64_t tl_pet_tick(TlPet *p, double dt, double *buffer, uint64_t capacity);

// Cached square JPEG thumbnail, or {"video":true} for front-end poster generation.
char *tl_thumbnail(const char *media_id, uint32_t side, const char *cache_dir);
char *tl_thumbnail_store(const char *media_id, uint32_t side, const char *frame_path, const char *cache_dir);
char *tl_display_image(const char *path, uint32_t max_side, const char *cache_dir);
char *tl_thumbnails_warm(const char *ids_json, uint32_t side, const char *cache_dir);
void tl_thumbnails_warm_cancel(void);
// LAN discovery and sync scheduling (see core/src/discovery/mod.rs).
/// device_kind: mac, iphone, ipad, android-phone, android-tablet, windows, linux (NULL: unsaid)
char *tl_discovery_start(const char *service_type, const char *device_name, const char *device_kind);
char *tl_discovery_status(void);
void tl_discovery_changed(void);
void tl_discovery_rediscover(void);
void tl_discovery_stop(void);
// The browser extension's receiver (see core/src/extension.rs).
char *tl_ext_serve(const char *options_json);
char *tl_ext_pair_begin(const char *addresses_json);
void tl_ext_pair_cancel(void);
char *tl_ext_clients(void);
char *tl_ext_remove(const char *id);
char *tl_ext_managed_status(void);
char *tl_ext_managed_check(const char *query_json);
char *tl_ext_managed_install(const char *repo);
bool tl_ext_take_open_settings(void);
// Tagging with a vision model (see core/src/ai): every app asks the core, the core asks the model.
/// The on-device engine (llama.cpp) is looked for in `dir` (empty: next to the program).
void tl_ai_set_engine_dir(const char *dir);
/// MLX's answer about the picture at `image` from the model in `model_dir`, or NULL with *error set.
typedef char *(*tl_mlx_describe)(const char *model_dir, const char *image, const char *system, const char *question, int32_t max_tokens, char **error);
typedef void (*tl_mlx_free)(char *text);
/// The Apple apps: MLX as the on-device engine, and the memory their GPU has for a model.
void tl_ai_set_mlx(tl_mlx_describe describe, tl_mlx_free free_text, uint64_t memory);
/// The tags for one picture (a TagRequest, see core/src/ai/mod.rs). Blocks: not on the main thread.
char *tl_ai_tag(const char *request_json);
void tl_ai_cancel(const char *job);
/// The tagging queue (core/src/tagging/mod.rs): start (a Start), control ("stop", "cancel", "end",
/// "pause", "resume", "hold" and "release" while someone uses the computer), its status once it is past `seen` or after `wait_ms` (blocks meanwhile; `frames`: the
/// caller answers `wants`), and the picture the status wants (empty: it cannot be read).
char *tl_tagging_start(const char *json);
char *tl_tagging_control(const char *step);
char *tl_tagging_status(uint64_t seen, uint32_t wait_ms, bool frames);
char *tl_tagging_frame(const char *media_id, const char *picture_path);
char *tl_ai_service_models(const char *service_json);
char *tl_ai_services(void);
char *tl_ai_service_save(const char *service_json);
char *tl_ai_service_check(const char *service_json);
char *tl_ai_service_remove(const char *id);
char *tl_ai_prompt(const char *model, const char *lang);
char *tl_ai_prompt_save(const char *model, const char *prompt_json);
char *tl_ai_tagger(const char *current, uint32_t memory_gb);
char *tl_ai_default_prompt(const char *lang);
// what a search means: core/src/search/mod.rs (`Question`); lang "" = the app's
char *tl_search(const char *question_json, const char *lang);
char *tl_search_suggest(const char *ask_json, const char *lang);
char *tl_ai_hardware(void);
/// CUDA for NVIDIA cards (core/src/ai/cuda.rs), from `repo` ("": the project's own). offer: how
/// large the download is; install: starts it (tl_model_status, tl_model_cancel); remove: true when
/// it finishes at the next start.
char *tl_ai_cuda_offer(const char *repo);
char *tl_ai_cuda_install(const char *repo);
char *tl_ai_cuda_remove(void);
void tl_ai_unload(void);
