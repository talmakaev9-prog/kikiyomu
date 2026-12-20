//! Kikiyomu desktop: a thin Tauri shell. Everything it does lives in `kikiyomu-core`.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod commands;

fn main() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(commands::App::default())
        .invoke_handler(tauri::generate_handler![
            commands::startup, commands::open_library, commands::move_library, commands::cancel_move, commands::delete_old_library, commands::reveal_library, commands::books, commands::import, commands::delete_book,
            commands::book_files, commands::get_progress, commands::set_progress, commands::set_audio_progress,
            commands::annotations, commands::add_annotation, commands::set_annotation_note, commands::delete_annotation,
            commands::settings, commands::set_setting, commands::jobs, commands::generate, commands::lanes, commands::stop_generating,
            commands::export_audiobook, commands::export_backup, commands::restore_backup, commands::merge_backup, commands::profiles, commands::save_profile, commands::local_voice, commands::piper_voices, commands::warm_preview, commands::save_custom_voice, commands::preview_profile, commands::preview_draft, commands::audio_folders, commands::add_audio_folder, commands::remove_audio_folder, commands::scan_audio_folders, commands::import_archive, commands::delete_profile, commands::set_default_profile, commands::providers, commands::add_provider, commands::remove_provider, commands::set_provider_key, commands::engine_voices, commands::story_preview, commands::story_download, commands::stories, commands::story_follow, commands::story_check, commands::story_check_due, commands::story_cancel, commands::dictionaries, commands::import_dictionary, commands::set_dictionary_enabled, commands::remove_dictionary, commands::lookup, commands::save_word, commands::vocabulary, commands::delete_word, commands::export_vocabulary,
            commands::server_check, commands::set_token, commands::kokoro_status, commands::features, commands::install_feature, commands::cancel_install, commands::restart_app, commands::remove_job, commands::generate_needs, commands::kokoro_benchmark,
        ])
        .build(tauri::generate_context!())
        .expect("Kikiyomu could not start")
        .run(|app, event| { if let tauri::RunEvent::ExitRequested { .. } = event { use tauri::Manager; commands::on_exit(&app.state::<commands::App>()); std::process::exit(0) } });
}
