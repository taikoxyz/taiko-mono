pub(crate) mod chain;
pub(crate) mod http;
pub(crate) mod vectors;

#[path = "../../tests/support/payload.rs"]
pub(crate) mod payload;

pub(crate) fn exported_metrics() -> String {
    prometheus::TextEncoder::new().encode_to_string(&prometheus::gather()).unwrap()
}
