#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod auth;
mod cloud;
mod p2p;
mod preferences;
mod service;
mod transport;
mod wire;

mod platform;
mod session;
mod ui;

fn main() {
    if service::dispatch() {
        return;
    }
    ui::run();
}
