//! One trusted shell launches exactly one child. No listening address or reusable endpoint.
use gargantua_contracts::{Fault, MAX_FRAME, failure};
use gargantua_runtime::Runtime;
use std::{
    io::{self, Read, Write},
    path::Path,
};

pub fn read_frame(mut input: impl Read, max: usize) -> io::Result<Option<Vec<u8>>> {
    let mut length = [0u8; 4];
    match input.read_exact(&mut length[..1]) {
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        other => other?,
    }
    input.read_exact(&mut length[1..])?;
    let size = u32::from_be_bytes(length) as usize;
    if size == 0 || size > max.min(MAX_FRAME) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "frame exceeds negotiated bounds",
        ));
    }
    let mut bytes = vec![0; size];
    input.read_exact(&mut bytes)?;
    Ok(Some(bytes))
}
pub fn write_frame(mut output: impl Write, body: &[u8]) -> io::Result<()> {
    if body.is_empty() || body.len() > MAX_FRAME {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid frame length",
        ));
    }
    output.write_all(&(body.len() as u32).to_be_bytes())?;
    output.write_all(body)?;
    output.flush()
}
pub fn serve(path: Option<&Path>, mut input: impl Read, mut output: impl Write) -> io::Result<()> {
    let mut runtime = match Runtime::open(path) {
        Ok(rt) => rt,
        Err(e) => {
            write_frame(&mut output, &serde_json::to_vec(&failure(None, &e))?)?;
            return Err(io::Error::other(e.kind));
        }
    };
    while let Some(request) = read_frame(&mut input, runtime.frame_limit())? {
        let response =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| runtime.dispatch(&request)));
        match response {
            Ok(reply) => write_frame(&mut output, &reply)?,
            Err(_) => {
                let error =
                    Fault::new("CoreFailure", "The service stopped. Reopen the connection.");
                write_frame(&mut output, &serde_json::to_vec(&failure(None, &error))?)?;
                return Err(io::Error::other(error.kind));
            }
        }
    }
    Ok(())
}
