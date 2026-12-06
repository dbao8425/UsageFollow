#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod agy_oauth;
mod antigravity_service;
mod browser_import;
mod chatgpt_service;
mod claude_code_log;
mod crypto_utils;
mod db;
mod desktop_import;
mod gemini_service;
mod ingest_server;
mod notify;
mod storage;
mod surface;
mod sync_service;
mod ui;
mod updater;
mod usage_service;

use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use crate::antigravity_service::AntigravityService;
use crate::chatgpt_service::ChatGptService;
use crate::db::UsageDatabase;
use crate::gemini_service::GeminiService;
use crate::notify::NotificationService;
use crate::sync_service::SyncService;
use crate::updater::UpdaterService;
use crate::usage_service::UsageService;

fn main() {
    let db = Arc::new(Mutex::new(UsageDatabase::open()));
    let claude_svc = UsageService::new(Arc::clone(&db));
    let agy_svc = AntigravityService::new(Arc::clone(&db));
    let gemini_svc = GeminiService::new(Arc::clone(&db));
    let chatgpt_svc = ChatGptService::new(Arc::clone(&db));
    let updater_svc = UpdaterService::new(Arc::clone(&db));
    let sync_svc = SyncService::new(Arc::clone(&db));
    let notify_svc = NotificationService::new(Arc::clone(&db));

    ingest_server::start(
        Arc::clone(&db),
        claude_svc.clone(),
        gemini_svc.clone(),
        agy_svc.clone(),
    );

    updater_svc.start_background_loop();
    sync_svc.start_background_loop();

    // Keep all providers fresh in the background even while the tray popup is closed
    {
        let c = claude_svc.clone();
        let a = agy_svc.clone();
        let g = gemini_svc.clone();
        let cg = chatgpt_svc.clone();
        let n = notify_svc.clone();
        thread::spawn(move || loop {
            c.refresh_blocking();
            a.refresh_blocking();
            g.refresh_blocking();
            cg.refresh_blocking();
            n.evaluate_all(&c, &a, &g, &cg);
            thread::sleep(Duration::from_secs(60));
        });
    }

    ui::run_app(
        claude_svc,
        agy_svc,
        gemini_svc,
        chatgpt_svc,
        updater_svc,
        sync_svc,
        notify_svc,
        db,
    );
}
