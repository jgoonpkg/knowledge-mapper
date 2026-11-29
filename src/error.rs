use std::fmt;

/// Errors produced by graph construction, serialization, and persistence operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    EmptyInput,
    ParseError(String),
    IoError(String),
    SerializationError(String),
    NotFound(String),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::EmptyInput => write!(f, "Input text cannot be empty"),
            Error::ParseError(msg) => write!(f, "Parse error: {}", msg),
            Error::IoError(msg) => write!(f, "I/O error: {}", msg),
            Error::SerializationError(msg) => write!(f, "Serialization error: {}", msg),
            Error::NotFound(msg) => write!(f, "Not found: {}", msg),
        }
    }
}

impl std::error::Error for Error {}

impl From<std::io::Error> for Error {
    fn from(err: std::io::Error) -> Self {
        Error::IoError(err.to_string())
    }
}

impl From<serde_json::Error> for Error {
    fn from(err: serde_json::Error) -> Self {
        Error::SerializationError(err.to_string())
    }
}

/// Identifies which stage of the Cognitive Mediator loop produced a failure or warning.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PipelineStage {
    Ingestion,
    GraphMerge,
    Query,
}

impl fmt::Display for PipelineStage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PipelineStage::Ingestion => write!(f, "Ingestion"),
            PipelineStage::GraphMerge => write!(f, "GraphMerge"),
            PipelineStage::Query => write!(f, "Query"),
        }
    }
}

/// Structured stage-level diagnostic for end-to-end `Source Text -> GraphData -> Query` execution.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PipelineDiagnostic {
    pub stage: PipelineStage,
    pub message: String,
    pub detail: Option<String>,
}

impl PipelineDiagnostic {
    pub fn new(stage: PipelineStage, message: impl Into<String>) -> Self {
        Self {
            stage,
            message: message.into(),
            detail: None,
        }
    }

    pub fn with_detail(mut self, detail: impl Into<String>) -> Self {
        self.detail = Some(detail.into());
        self
    }
}

impl fmt::Display for PipelineDiagnostic {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.detail {
            Some(d) => write!(f, "[{} failure] {}: {}", self.stage, self.message, d),
            None => write!(f, "[{} failure] {}", self.stage, self.message),
        }
    }
}

impl std::error::Error for PipelineDiagnostic {}
