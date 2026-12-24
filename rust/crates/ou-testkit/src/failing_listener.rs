//! A listener that cannot take a connection yet.

use rustix::process::{getrlimit, setrlimit, Resource, Rlimit};
use std::io;
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use tokio::net::TcpListener;

/// What keeps a [`TcpListener`] of 127.0.0.1 from taking the connection that waits for it: the
/// test's process may open no more files until [`FailingListener::recovers`]. That holds for the
/// whole process, so the test needs one of its own, as nextest gives to each.
#[derive(Debug)]
pub struct FailingListener {
    address: SocketAddr,
    former: Rlimit,
    _waiting: TcpStream,
}

impl FailingListener {
    /// It, and the listener, for what is to go on after such a failure.
    pub fn new() -> io::Result<(Self, TcpListener)> {
        let listener = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        let address = listener.local_addr()?;
        let waiting = TcpStream::connect(address)?;
        listener.set_nonblocking(true)?;
        let listener = TcpListener::from_std(listener)?;
        let former = getrlimit(Resource::Nofile);
        let none = Rlimit {
            current: Some(0),
            ..former
        };
        setrlimit(Resource::Nofile, none)?;
        let failing = Self {
            address,
            former,
            _waiting: waiting,
        };
        Ok((failing, listener))
    }

    /// From now on the listener takes connections, the one that waited first. Where to reach it.
    pub fn recovers(self) -> io::Result<SocketAddr> {
        setrlimit(Resource::Nofile, self.former)?;
        Ok(self.address)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    use tokio::time::timeout;

    #[tokio::test]
    async fn it_fails_until_it_recovers() -> io::Result<()> {
        let (failing, listener) = FailingListener::new()?;
        assert!(listener.accept().await.is_err());
        assert!(listener.accept().await.is_err());

        let address = failing.recovers()?;
        listener.accept().await?;
        let client = tokio::net::TcpStream::connect(address).await?;
        let (_, peer) = listener.accept().await?;
        assert_eq!(peer, client.local_addr()?);
        // It waits for the next one as any listener does.
        let next = timeout(Duration::from_millis(50), listener.accept()).await;
        assert!(next.is_err());
        Ok(())
    }
}
