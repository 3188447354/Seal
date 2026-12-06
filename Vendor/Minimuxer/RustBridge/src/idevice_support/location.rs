use idevice::{
    dvt::{location_simulation::LocationSimulationClient, remote_server::RemoteServerClient},
    IdeviceError, ReadWrite,
};
use std::{io, time::Duration};
use tokio::sync::{mpsc, oneshot, Mutex};

use super::rsd::{connect_to_rsd_services, with_rsd_service_timeout};

#[derive(Clone, Copy)]
enum Command {
    Start(f64, f64),
    Update(f64, f64),
    Stop,
}

type Request = (Command, oneshot::Sender<Result<(), IdeviceError>>);
static SESSION: Mutex<Option<mpsc::Sender<Request>>> = Mutex::const_new(None);
const COMMAND_TIMEOUT: Duration = Duration::from_secs(5);

fn disconnected() -> IdeviceError {
    IdeviceError::Socket(io::Error::new(
        io::ErrorKind::NotConnected,
        "Location simulation session disconnected",
    ))
}

pub(crate) async fn set(latitude: f64, longitude: f64, start: bool) -> Result<(), IdeviceError> {
    if !(-90.0..=90.0).contains(&latitude) || !(-180.0..=180.0).contains(&longitude) {
        return Err(IdeviceError::InvalidArgument);
    }
    request(if start {
        Command::Start(latitude, longitude)
    } else {
        Command::Update(latitude, longitude)
    })
    .await
}

pub(crate) async fn stop() -> Result<(), IdeviceError> {
    request(Command::Stop).await
}

pub(crate) async fn is_active() -> bool {
    SESSION.lock().await.as_ref().is_some_and(|sender| !sender.is_closed())
}

async fn request(command: Command) -> Result<(), IdeviceError> {
    let mut session = SESSION.lock().await;
    if session.as_ref().is_some_and(mpsc::Sender::is_closed) {
        *session = None;
    }
    if session.is_none() {
        if matches!(command, Command::Update(..)) {
            return Err(disconnected());
        }
        let server = with_rsd_service_timeout(
            connect_to_rsd_services::<RemoteServerClient<Box<dyn ReadWrite>>>(),
        ).await?;
        let (sender, receiver) = mpsc::channel(1);
        tokio::spawn(run_session(server, receiver));
        *session = Some(sender);
    }
    let (reply, result) = oneshot::channel();
    let sender = session.as_ref().ok_or_else(disconnected)?;
    let outcome = if sender.send((command, reply)).await.is_ok() {
        result.await.unwrap_or_else(|_| Err(disconnected()))
    } else {
        Err(disconnected())
    };
    if outcome.is_err() || matches!(command, Command::Stop) {
        *session = None;
    }
    outcome
}

async fn run_session(
    mut server: RemoteServerClient<Box<dyn ReadWrite>>,
    mut incoming: mpsc::Receiver<Request>,
) {
    let Some(mut next) = incoming.recv().await else { return };
    let disconnected = server.disconnect_waiter();
    tokio::pin!(disconnected);
    let mut location = match with_rsd_service_timeout(LocationSimulationClient::new(&mut server)).await {
        Ok(location) => location,
        Err(error) => {
            let _ = next.1.send(Err(error));
            return;
        }
    };
    loop {
        let (command, reply) = next;
        let exchange = async {
            match command {
                Command::Start(latitude, longitude) | Command::Update(latitude, longitude) => {
                    location.set(latitude, longitude).await
                }
                Command::Stop => location.clear().await,
            }
        };
        let result = match tokio::time::timeout(COMMAND_TIMEOUT, exchange).await {
            Ok(result) => result,
            Err(_) => Err(IdeviceError::Socket(io::Error::new(
                io::ErrorKind::TimedOut,
                "Location simulation request timed out",
            ))),
        };
        let finished = result.is_err() || matches!(command, Command::Stop);
        if finished {
            // Close the DVT transport before reporting that its owner has finished.
            drop(location);
            drop(server);
            let _ = reply.send(result);
            return;
        }
        let _ = reply.send(result);
        tokio::select! {
            _ = &mut disconnected => return,
            received = incoming.recv() => match received {
                Some(received) => next = received,
                None => return,
            },
        }
    }
}
