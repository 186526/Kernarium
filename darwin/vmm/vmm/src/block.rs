// SPDX-License-Identifier: GPL-2.0-or-later
//! The virtio-blk front end: one raw image per device.
//!
//! The guest reads its own partition table, so the device serves the image
//! byte for byte and parses nothing. A request's I/O runs on the queue's own
//! worker thread, and the vCPU thread returns from the exit that queued it.

use std::path::PathBuf;

use crate::{Error, Result};

/// `VIRTIO_BLK_F_RO`: the device is read-only.
pub const FEATURE_READ_ONLY: u64 = 1 << 5;
/// `VIRTIO_BLK_F_FLUSH`: the guest may ask the device to flush.
pub const FEATURE_FLUSH: u64 = 1 << 9;
/// `VIRTIO_F_VERSION_1`: the modern device layout.
pub const FEATURE_VERSION_1: u64 = 1 << 32;

/// `VIRTIO_BLK_T_IN`: the guest reads into its buffers.
pub const REQUEST_IN: u32 = 0;
/// `VIRTIO_BLK_T_OUT`: the guest writes its buffers to the image.
pub const REQUEST_OUT: u32 = 1;
/// `VIRTIO_BLK_T_FLUSH`.
pub const REQUEST_FLUSH: u32 = 4;
/// `VIRTIO_BLK_T_GET_ID`.
pub const REQUEST_GET_ID: u32 = 8;

/// The sector size a virtio-blk request counts in.
pub const SECTOR_SIZE: u64 = 512;

/// One device's backing image.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Image {
    /// The path the image was configured with.
    pub path: PathBuf,
    /// Whether the guest may write it.
    pub read_only: bool,
}

/// What a request's header word names.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RequestType {
    /// A read of the guest's buffers.
    Read,
    /// A write of the guest's buffers.
    Write,
    /// A flush of the image.
    Flush,
    /// A read of the device's serial number.
    GetId,
    /// A request type this build does not serve.
    Unsupported(u32),
}

impl RequestType {
    /// The type a header word names.
    pub fn of(code: u32) -> Self {
        match code {
            REQUEST_IN => RequestType::Read,
            REQUEST_OUT => RequestType::Write,
            REQUEST_FLUSH => RequestType::Flush,
            REQUEST_GET_ID => RequestType::GetId,
            code => RequestType::Unsupported(code),
        }
    }

    /// The header word the type is encoded as.
    pub fn code(self) -> u32 {
        match self {
            RequestType::Read => REQUEST_IN,
            RequestType::Write => REQUEST_OUT,
            RequestType::Flush => REQUEST_FLUSH,
            RequestType::GetId => REQUEST_GET_ID,
            RequestType::Unsupported(code) => code,
        }
    }
}

/// The 16-byte header every request starts with.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RequestHeader {
    /// The request type.
    pub request_type: RequestType,
    /// The sector the request starts at; unused by a flush and an id read.
    pub sector: u64,
}

impl RequestHeader {
    /// The header's size on the wire.
    pub const SIZE: usize = 16;

    /// The header a request's first descriptor carries, or `None` when the
    /// descriptor is shorter than a header.
    pub fn parse(bytes: &[u8]) -> Option<Self> {
        let bytes: [u8; Self::SIZE] = bytes.get(..Self::SIZE)?.try_into().ok()?;
        let request_type = u32::from_le_bytes(bytes[0..4].try_into().ok()?);
        let sector = u64::from_le_bytes(bytes[8..16].try_into().ok()?);
        Some(RequestHeader {
            request_type: RequestType::of(request_type),
            sector,
        })
    }

    /// The bytes a request's first descriptor carries.
    pub fn encode(self) -> [u8; Self::SIZE] {
        let mut bytes = [0_u8; Self::SIZE];
        bytes[0..4].copy_from_slice(&self.request_type.code().to_le_bytes());
        bytes[8..16].copy_from_slice(&self.sector.to_le_bytes());
        bytes
    }

    /// The image offset the request starts at.
    pub fn offset(&self) -> u64 {
        self.sector.saturating_mul(SECTOR_SIZE)
    }
}

/// The feature bits the device offers for its images.
pub fn features(images: &[Image]) -> u64 {
    let mut features = FEATURE_FLUSH | FEATURE_VERSION_1;
    if images.iter().all(|image| image.read_only) {
        features |= FEATURE_READ_ONLY;
    }
    features
}

/// One virtio-blk device.
#[derive(Clone, Debug)]
pub struct BlockDevice {
    images: Vec<Image>,
}

impl BlockDevice {
    /// A device over the configured images.
    pub fn new(images: Vec<Image>) -> Self {
        BlockDevice { images }
    }

    /// The images, in configuration order.
    pub fn images(&self) -> &[Image] {
        &self.images
    }

    /// The feature bits this device offers.
    pub fn features(&self) -> u64 {
        features(&self.images)
    }

    /// Serves one request from the queue's worker thread.
    pub fn serve(&mut self, image_index: usize, _header: &RequestHeader) -> Result<()> {
        if image_index >= self.images.len() {
            return Err(Error::InvalidConfiguration(format!(
                "no block image is configured at index {image_index}"
            )));
        }
        Err(Error::Unsupported("BlockDevice::serve"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn image(path: &str, read_only: bool) -> Image {
        Image {
            path: PathBuf::from(path),
            read_only,
        }
    }

    #[test]
    fn a_request_header_round_trips_through_its_wire_bytes() {
        let header = RequestHeader {
            request_type: RequestType::Write,
            sector: 0x0102_0304,
        };
        assert_eq!(RequestHeader::parse(&header.encode()), Some(header));
        assert_eq!(header.offset(), 0x0102_0304 * SECTOR_SIZE);
        assert_eq!(header.encode()[4..8], [0, 0, 0, 0]);
    }

    #[test]
    fn a_short_descriptor_carries_no_header() {
        assert_eq!(RequestHeader::parse(&[0; 8]), None);
    }

    #[test]
    fn an_unknown_request_type_keeps_its_code() {
        assert_eq!(RequestType::of(9), RequestType::Unsupported(9));
        assert_eq!(RequestType::Unsupported(9).code(), 9);
    }

    #[test]
    fn the_read_only_feature_follows_the_image_set() {
        assert_eq!(
            features(&[image("a", true)]),
            FEATURE_FLUSH | FEATURE_VERSION_1 | FEATURE_READ_ONLY
        );
        assert_eq!(
            features(&[image("a", true), image("b", false)]),
            FEATURE_FLUSH | FEATURE_VERSION_1
        );
    }

    #[test]
    fn an_image_index_the_device_does_not_have_is_refused() {
        let mut device = BlockDevice::new(vec![image("a", true)]);
        let header = RequestHeader {
            request_type: RequestType::Read,
            sector: 0,
        };
        assert!(matches!(
            device.serve(1, &header),
            Err(Error::InvalidConfiguration(_))
        ));
        assert!(matches!(
            device.serve(0, &header),
            Err(Error::Unsupported(_))
        ));
    }
}
