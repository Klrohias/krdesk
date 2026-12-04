use super::*;
use crate::{cloud, p2p::Signaling};

pub(super) async fn run(
    mut credentials: watch::Receiver<Option<Credentials>>,
    gate: Arc<Mutex<Gate>>,
    scope: Scope,
    events: Events,
    mut stop: watch::Receiver<bool>,
) {
    while !*stop.borrow() {
        let current = credentials.borrow_and_update().clone();
        let Some(current) = current else {
            status(&events, false, None);
            tokio::select! {
                _ = stop.changed() => break,
                revision = credentials.changed() => if revision.is_err() { break; },
            }
            continue;
        };
        match Signaling::new(current) {
            Ok(api) => {
                let api = Arc::new(api);
                let (session_stop, stopped) = watch::channel(false);
                let mut attempt = JoinSet::new();
                let interrupted = {
                    let announce = announce(&api, &gate, scope, &events, stopped, &mut attempt);
                    tokio::select! {
                        _ = stop.changed() => true,
                        revision = credentials.changed() => revision.is_err(),
                        _ = announce => false,
                    }
                };
                session_stop.send_replace(true);
                tokio::join!(withdraw(&api), drain(&mut attempt));
                if interrupted {
                    break;
                }
                continue;
            }
            Err(error) => status(&events, false, Some(error.to_string())),
        }
        tokio::select! {
            _ = stop.changed() => break,
            revision = credentials.changed() => if revision.is_err() { break; },
        }
    }
}

async fn withdraw(api: &Signaling) {
    let _ = time::timeout(Duration::from_millis(800), api.presence(false)).await;
}

async fn drain(attempt: &mut JoinSet<Result<()>>) {
    let _ = time::timeout(Duration::from_millis(850), async {
        while attempt.join_next().await.is_some() {}
    })
    .await;
}

fn status(events: &Events, online: bool, error: Option<String>) {
    let _ = events.send(HostEvent::CloudStatus { online, error });
}

async fn announce(
    api: &Arc<Signaling>,
    gate: &Arc<Mutex<Gate>>,
    scope: Scope,
    events: &Events,
    stop: watch::Receiver<bool>,
    attempt: &mut JoinSet<Result<()>>,
) {
    let mut ticker = time::interval(Duration::from_secs(2));
    ticker.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut lease = None::<time::Instant>;
    let mut bound = None;
    let mut active_invite = None;
    loop {
        tokio::select! {
            _ = ticker.tick() => {
                if !desktop::available(scope) {
                    attempt.abort_all();
                    if lease.take().is_some() { withdraw(api).await; }
                    status(events, false, Some("当前 Windows 桌面不可用".into()));
                    continue;
                }
                let poll = async {
                    if bound.is_none() {
                        bound = Some((api.bind().await?, api.stun().await?));
                    }
                    if lease.is_none_or(|at| at.elapsed() >= Duration::from_secs(10)) {
                        api.presence(true).await?;
                        lease = Some(time::Instant::now());
                    }
                    api.pending().await
                };
                let pending = match time::timeout(Duration::from_secs(5), poll).await {
                    Ok(Ok(pending)) => pending,
                    Ok(Err(error)) => {
                        if cloud::registration_unavailable(&error) {
                            attempt.abort_all();
                            bound = None;
                            if lease.take().is_some() { withdraw(api).await; }
                        }
                        status(events, false, Some(error.to_string()));
                        continue;
                    }
                    Err(_) => {
                        status(events, false, Some("云平台接入状态更新超时".into()));
                        continue;
                    }
                };
                status(events, true, None);
                let Some((own, stun)) = &bound else { continue };
                for invite in pending.into_iter().take(16).filter(|invite| invite.addressed_to(*own)) {
                    if !api.permits(&invite) || !attempt.is_empty() || gate.lock().map_or(true, |gate| gate.busy()) {
                        if active_invite != Some(invite.id) {
                            let _ = time::timeout(Duration::from_millis(500), api.answer(&invite, None)).await;
                        }
                        continue;
                    }
                    active_invite = Some(invite.id);
                    let gate = gate.clone();
                    let events = events.clone();
                    let stop = stop.clone();
                    let stun = stun.clone();
                    let api = api.clone();
                    attempt.spawn(async move {
                        let id = invite.id;
                        let result = async {
                            let mut closed = stop.clone();
                            let (peer, admission) = tokio::select! {
                                _ = closed.changed() => return Ok(()),
                                result = p2p::accept(&api, &stun, invite) => result?,
                            };
                            serve(&peer.connection, gate, scope, &events, stop, Some(admission)).await
                        }.await;
                        if let Err(error) = result {
                            api.cancel(id).await;
                            return Err(error);
                        }
                        Ok(())
                    });
                }
            }
            joined = attempt.join_next(), if !attempt.is_empty() => {
                active_invite = None;
                if let Some(Ok(Err(error))) = joined {
                    status(events, lease.is_some(), Some(error.to_string()));
                }
            }
        }
    }
}
