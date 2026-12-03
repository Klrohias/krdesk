#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod auth;
mod cloud;
mod preferences;
mod transport;
mod wire;

mod platform;
mod session;
mod ui;

fn main() {
    ui::run();
}
