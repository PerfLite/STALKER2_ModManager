use thiserror::Error;

#[derive(Debug, Error)]
pub enum S2mmError {
    #[error("Game directory is not set or invalid")]
    GameNotSet,

    #[error("Game directory is not writable. Run as administrator if installed in Program Files")]
    NotWritable,

    #[error("Mod not found: {0}")]
    ModNotFound(String),

    #[error("Profile not found: {0}")]
    ProfileNotFound(String),

    #[error("Mod files not found on disk")]
    FilesMissing,

    #[error("File already exists: {0}")]
    FileExists(String),

    #[error("Game is currently running")]
    GameRunning,

    #[error("No .pak files in this mod")]
    NoPakFiles,

    #[error("No conflicts for this mod")]
    NoConflicts,

    #[error("Archive extraction failed: {0}")]
    ArchiveError(String),

    #[error("I/O error on {path}: {message}")]
    Io { path: String, message: String },

    #[error("{0}")]
    Other(String),
}

pub type Result<T> = std::result::Result<T, S2mmError>;

impl From<std::io::Error> for S2mmError {
    fn from(e: std::io::Error) -> Self {
        S2mmError::Io {
            path: String::new(),
            message: e.to_string(),
        }
    }
}

impl From<serde_json::Error> for S2mmError {
    fn from(e: serde_json::Error) -> Self {
        S2mmError::Other(e.to_string())
    }
}

pub fn friendly_io_error(err: &std::io::Error, file_name: &str) -> S2mmError {
    match err.raw_os_error() {
        Some(5) => S2mmError::Io {
            path: file_name.to_string(),
            message: format!(
                "Permission denied for {file_name}. Run as administrator if the game is in Program Files."
            ),
        },
        Some(32) | Some(33) => S2mmError::Io {
            path: file_name.to_string(),
            message: format!(
                "File {file_name} is in use by another program (likely the game is running)."
            ),
        },
        Some(112) | Some(39) => S2mmError::Io {
            path: file_name.to_string(),
            message: format!("Not enough disk space for {file_name}."),
        },
        _ => S2mmError::Io {
            path: file_name.to_string(),
            message: err.to_string(),
        },
    }
}
