// Jackson Coxson
// Ported from pymobiledevice3

use tracing::warn;

use crate::{
    IdeviceError, ReadWrite, RemoteXpcClient,
    xpc::{self, XPCObject},
};

mod app_service;
mod diagnosticsservice;
#[cfg(feature = "display_stream")]
pub mod display_stream;
mod errors;
#[cfg(feature = "display_stream")]
pub mod hid;
mod location_service;
mod openstdiosocket;
mod orientation_service;
mod pasteboard_service;
mod screencaptureservices;
pub use app_service::*;
pub use diagnosticsservice::*;
#[cfg(feature = "display_stream")]
pub use display_stream::*;
pub use errors::CoreDeviceError;
#[cfg(feature = "display_stream")]
pub use hid::*;
pub use location_service::*;
pub use openstdiosocket::*;
pub use orientation_service::*;
pub use pasteboard_service::*;
pub use screencaptureservices::*;

const CORE_SERVICE_VERSION: &str = "443.18";

#[derive(Debug)]
pub struct CoreDeviceServiceClient<R: ReadWrite> {
    inner: RemoteXpcClient<R>,
}

impl<R: ReadWrite> CoreDeviceServiceClient<R> {
    pub async fn new(inner: R) -> Result<Self, IdeviceError> {
        let mut client = RemoteXpcClient::new(inner).await?;
        client.do_handshake().await?;
        Ok(Self { inner: client })
    }

    pub async fn invoke_with_plist(
        &mut self,
        feature: impl Into<String>,
        input: plist::Dictionary,
    ) -> Result<plist::Value, IdeviceError> {
        let input: XPCObject = plist::Value::Dictionary(input).into();
        let input = input.to_dictionary().unwrap();
        self.invoke(feature, Some(input)).await
    }

    /// Invokes a CoreDevice streaming feature and collects the values pushed on
    /// its side channel until the device sends `finishStreaming`.
    pub async fn stream_invoke_with_plist(
        &mut self,
        feature: impl Into<String>,
        input: plist::Dictionary,
    ) -> Result<Vec<plist::Value>, IdeviceError> {
        const STREAM_STATUS_KEY: &str = "CoreDevice.XPCMessageKey.sideChannelStatus";
        const STREAM_PUSHING_KEY: &str = "pushing";
        const STREAM_ELEMENTS_KEY: &str = "elements";
        const STREAM_FINISH_KEY: &str = "finishStreaming";
        const STREAM_RECEIVED_ERROR_KEY: &str = "receivedError";

        let feature = feature.into();
        let side_channel = uuid::Uuid::new_v4();
        let mut core_device_version = xpc::Dictionary::new();
        core_device_version.insert(
            "components".into(),
            XPCObject::Array(vec![XPCObject::UInt64(629), XPCObject::UInt64(3)]),
        );
        core_device_version.insert(
            "originalComponentsCount".into(),
            XPCObject::Int64(2),
        );
        core_device_version.insert(
            "stringValue".into(),
            XPCObject::String("629.3".into()),
        );

        let mut stream_proxy = xpc::Dictionary::new();
        stream_proxy.insert("sideChannel".into(), XPCObject::Uuid(side_channel));
        let mut wrapped_input = xpc::Dictionary::new();
        wrapped_input.insert(
            "actualInput".into(),
            XPCObject::from(plist::Value::Dictionary(input)),
        );
        wrapped_input.insert(
            "streamProxy".into(),
            XPCObject::Dictionary(stream_proxy),
        );

        let mut request = xpc::Dictionary::new();
        request.insert(
            "CoreDevice.CoreDeviceDDIProtocolVersion".into(),
            XPCObject::Int64(2),
        );
        request.insert(
            "CoreDevice.coreDeviceVersion".into(),
            XPCObject::Dictionary(core_device_version),
        );
        request.insert(
            "CoreDevice.deviceIdentifier".into(),
            XPCObject::String(uuid::Uuid::new_v4().to_string()),
        );
        request.insert(
            "CoreDevice.featureIdentifier".into(),
            XPCObject::String(feature.clone()),
        );
        request.insert("CoreDevice.action".into(), XPCObject::Dictionary(Default::default()));
        request.insert(
            "CoreDevice.input".into(),
            XPCObject::Dictionary(wrapped_input),
        );
        request.insert(
            "CoreDevice.invocationIdentifier".into(),
            XPCObject::String(uuid::Uuid::new_v4().to_string()),
        );

        self.inner.send_object(XPCObject::Dictionary(request), true).await?;

        let mut values = Vec::new();
        loop {
            let response = self.inner.recv().await?;
            let response = response
                .as_dictionary()
                .ok_or(crate::services::core_device::CoreDeviceError::MalformedField("root"))?;
            let status = response
                .get(STREAM_STATUS_KEY)
                .and_then(plist::Value::as_dictionary)
                .ok_or(crate::services::core_device::CoreDeviceError::MalformedField(
                    "sideChannelStatus",
                ))?;

            if let Some(error) = status.get(STREAM_RECEIVED_ERROR_KEY) {
                return Err(crate::services::core_device::CoreDeviceError::DeviceError(
                    format!("{feature} stream failed: {error:?}"),
                )
                .into());
            }
            if status.contains_key(STREAM_FINISH_KEY) {
                break;
            }

            let elements = status
                .get(STREAM_PUSHING_KEY)
                .and_then(plist::Value::as_dictionary)
                .and_then(|pushing| pushing.get(STREAM_ELEMENTS_KEY))
                .and_then(plist::Value::as_array)
                .ok_or(crate::services::core_device::CoreDeviceError::MalformedField(
                    "sideChannelStatus.pushing.elements",
                ))?;
            values.extend(elements.iter().cloned());
        }

        Ok(values)
    }

    pub async fn invoke_with_plist_action(
        &mut self,
        feature: impl Into<String>,
        input: plist::Dictionary,
        action_identifier: impl Into<String>,
    ) -> Result<plist::Value, IdeviceError> {
        let input: XPCObject = plist::Value::Dictionary(input).into();
        let input = input.to_dictionary().unwrap();
        self.invoke_inner(feature, Some(input), Some(action_identifier.into()))
            .await
    }

    pub async fn invoke(
        &mut self,
        feature: impl Into<String>,
        input: Option<crate::xpc::Dictionary>,
    ) -> Result<plist::Value, IdeviceError> {
        self.invoke_inner(feature, input, None).await
    }

    async fn invoke_inner(
        &mut self,
        feature: impl Into<String>,
        input: Option<crate::xpc::Dictionary>,
        action_identifier: Option<String>,
    ) -> Result<plist::Value, IdeviceError> {
        let feature = feature.into();
        let input: crate::xpc::XPCObject = match input {
            Some(i) => i.into(),
            None => crate::xpc::Dictionary::new().into(),
        };

        let mut req = xpc::Dictionary::new();
        let protocol_version = if action_identifier.is_some() { 2 } else { 0 };
        req.insert(
            "CoreDevice.CoreDeviceDDIProtocolVersion".into(),
            XPCObject::Int64(protocol_version),
        );
        req.insert("CoreDevice.action".into(), xpc::Dictionary::new().into());
        req.insert(
            "CoreDevice.coreDeviceVersion".into(),
            create_xpc_version_from_string(CORE_SERVICE_VERSION).into(),
        );
        req.insert(
            "CoreDevice.deviceIdentifier".into(),
            XPCObject::String(uuid::Uuid::new_v4().to_string()),
        );
        req.insert(
            "CoreDevice.featureIdentifier".into(),
            XPCObject::String(feature),
        );
        req.insert("CoreDevice.input".into(), input);
        req.insert(
            "CoreDevice.invocationIdentifier".into(),
            XPCObject::String(uuid::Uuid::new_v4().to_string()),
        );
        if let Some(action_identifier) = action_identifier {
            req.insert(
                "CoreDevice.actionIdentifier".into(),
                XPCObject::String(action_identifier),
            );
        }

        self.inner.send_object(req, true).await?;
        let res = self.inner.recv().await?;
        let mut res = match res {
            plist::Value::Dictionary(d) => d,
            _ => {
                warn!("XPC response was not a dictionary");
                return Err(CoreDeviceError::MalformedField("(root)").into());
            }
        };

        let res = match res.remove("CoreDevice.output") {
            Some(r) => r,
            None => {
                // The device replied with an error rather than an output. Surface
                // its contents (commonly under "CoreDevice.error") so callers can
                // see why a feature invocation was rejected.
                warn!("XPC response did not have an output: {res:?}");
                return match res.get("CoreDevice.error") {
                    Some(e) => Err(CoreDeviceError::DeviceError(format!("{e:?}")).into()),
                    None => Err(CoreDeviceError::MissingField("CoreDevice.output").into()),
                };
            }
        };

        Ok(res)
    }
}

fn create_xpc_version_from_string(version: impl Into<String>) -> xpc::Dictionary {
    let version: String = version.into();
    let mut collected_version = Vec::new();
    version.split('.').for_each(|x| {
        if let Ok(x) = x.parse() {
            collected_version.push(XPCObject::UInt64(x));
        }
    });

    let mut res = xpc::Dictionary::new();
    res.insert(
        "originalComponentsCount".into(),
        XPCObject::Int64(collected_version.len() as i64),
    );
    res.insert("components".into(), XPCObject::Array(collected_version));
    res.insert("stringValue".into(), XPCObject::String(version));
    res
}
