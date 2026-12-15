use axum_server::tls_rustls::RustlsConfig;
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair, SanType};
use std::fs;
use std::net::IpAddr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

#[derive(Clone)]
pub struct LocalTlsBundle {
    pub cert_path: PathBuf,
    pub key_path: PathBuf,
    pub cert_pem: Vec<u8>,
}

pub fn ensure_local_tls_cert(tls_dir: &Path) -> Result<LocalTlsBundle, String> {
    fs::create_dir_all(tls_dir).map_err(|e| format!("create tls dir: {e}"))?;
    let cert_path = tls_dir.join("cert.pem");
    let key_path = tls_dir.join("key.pem");

    if cert_path.exists() && key_path.exists() {
        let cert_pem = fs::read(&cert_path).map_err(|e| format!("read cert: {e}"))?;
        if !cert_pem.is_empty() {
            return Ok(LocalTlsBundle {
                cert_path,
                key_path,
                cert_pem,
            });
        }
    }

    let mut params = CertificateParams::new(vec!["localhost".to_string()])
        .map_err(|e| format!("cert params: {e}"))?;
    params.subject_alt_names = vec![
        SanType::DnsName("localhost".try_into().map_err(|e| format!("san dns: {e}"))?),
        SanType::IpAddress(IpAddr::V4(std::net::Ipv4Addr::new(127, 0, 0, 1))),
    ];
    let mut dn = DistinguishedName::new();
    dn.push(DnType::CommonName, "Dash Local HTTPS");
    params.distinguished_name = dn;

    let key_pair = KeyPair::generate().map_err(|e| format!("keygen: {e}"))?;
    let cert = params
        .self_signed(&key_pair)
        .map_err(|e| format!("self-sign: {e}"))?;

    let cert_pem_str = cert.pem();
    let key_pem_str = key_pair.serialize_pem();

    fs::write(&cert_path, cert_pem_str.as_bytes()).map_err(|e| format!("write cert: {e}"))?;
    fs::write(&key_path, key_pem_str.as_bytes()).map_err(|e| format!("write key: {e}"))?;
    let _ = fs::set_permissions(&cert_path, fs::Permissions::from_mode(0o600));
    let _ = fs::set_permissions(&key_path, fs::Permissions::from_mode(0o600));

    Ok(LocalTlsBundle {
        cert_path,
        key_path,
        cert_pem: cert_pem_str.into_bytes(),
    })
}

pub async fn build_server_tls_config(bundle: &LocalTlsBundle) -> Result<RustlsConfig, String> {
    RustlsConfig::from_pem_file(&bundle.cert_path, &bundle.key_path)
        .await
        .map_err(|e| format!("rustls server config: {e}"))
}

pub fn build_pinned_local_client(cert_pem: &[u8]) -> Result<reqwest::Client, String> {
    let cert = reqwest::Certificate::from_pem(cert_pem)
        .map_err(|e| format!("parse local cert for reqwest: {e}"))?;
    reqwest::Client::builder()
        .add_root_certificate(cert)
        .timeout(std::time::Duration::from_secs(120))
        .build()
        .map_err(|e| format!("build local https client: {e}"))
}
