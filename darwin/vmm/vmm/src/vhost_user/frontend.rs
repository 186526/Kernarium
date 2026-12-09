// SPDX-License-Identifier: GPL-2.0-or-later
//! The vhost-user wire protocol, as `darwin/device/vhost_user/` speaks it.
//!
//! The header is three `u32` values, and the request number selects the
//! payload behind it. The numbers are the ones
//! `vhost_user_protocol.hpp:17-40` gives them.

/// The header's size on the wire.
pub const HEADER_SIZE: usize = 12;

/// The version word's mask.
pub const VERSION_MASK: u32 = 0x3;

/// The version this side speaks.
pub const VERSION: u32 = 1;

/// The flag that marks a message as a reply.
pub const FLAG_REPLY: u32 = 1 << 2;

/// The flag that asks the peer to reply.
pub const FLAG_NEED_REPLY: u32 = 1 << 3;

/// The vhost-user protocol feature bit, which is not a virtio one.
pub const VHOST_FEATURE_PROTOCOL: u64 = 1 << 30;

/// `VIRTIO_F_VERSION_1`, the one virtio bit the transport offers itself.
pub const VIRTIO_FEATURE_VERSION_1: u64 = 1 << 32;

/// `VHOST_USER_PROTOCOL_F_MQ`.
pub const PROTOCOL_FEATURE_MULTIPLE_QUEUES: u64 = 1 << 0;
/// `VHOST_USER_PROTOCOL_F_REPLY_ACK`.
pub const PROTOCOL_FEATURE_REPLY_ACK: u64 = 1 << 3;
/// `VHOST_USER_PROTOCOL_F_SLAVE_REQ`.
pub const PROTOCOL_FEATURE_SLAVE_REQUEST: u64 = 1 << 5;
/// `VHOST_USER_PROTOCOL_F_CONFIG`.
pub const PROTOCOL_FEATURE_CONFIG: u64 = 1 << 9;

/// The requests a front end sends, with the numbers the device server reads.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Request {
    /// `GET_FEATURES`.
    GetFeatures,
    /// `SET_FEATURES`.
    SetFeatures,
    /// `SET_OWNER`.
    SetOwner,
    /// `RESET_OWNER`.
    ResetOwner,
    /// `SET_MEM_TABLE`.
    SetMemTable,
    /// `SET_VRING_NUM`.
    SetVringNum,
    /// `SET_VRING_ADDR`.
    SetVringAddr,
    /// `SET_VRING_BASE`.
    SetVringBase,
    /// `GET_VRING_BASE`.
    GetVringBase,
    /// `SET_VRING_KICK`.
    SetVringKick,
    /// `SET_VRING_CALL`.
    SetVringCall,
    /// `GET_PROTOCOL_FEATURES`.
    GetProtocolFeatures,
    /// `SET_PROTOCOL_FEATURES`.
    SetProtocolFeatures,
    /// `GET_QUEUE_NUM`.
    GetQueueNum,
    /// `SET_VRING_ENABLE`.
    SetVringEnable,
    /// `GET_CONFIG`.
    GetConfig,
    /// `SET_CONFIG`.
    SetConfig,
    /// `VRING_KICK`, the in-band notification.
    VringKick,
    /// A request number this build does not send.
    Unknown(u32),
}

impl Request {
    /// The request a header word names.
    pub fn of(code: u32) -> Self {
        match code {
            1 => Request::GetFeatures,
            2 => Request::SetFeatures,
            3 => Request::SetOwner,
            4 => Request::ResetOwner,
            5 => Request::SetMemTable,
            8 => Request::SetVringNum,
            9 => Request::SetVringAddr,
            10 => Request::SetVringBase,
            11 => Request::GetVringBase,
            12 => Request::SetVringKick,
            13 => Request::SetVringCall,
            15 => Request::GetProtocolFeatures,
            16 => Request::SetProtocolFeatures,
            17 => Request::GetQueueNum,
            18 => Request::SetVringEnable,
            24 => Request::GetConfig,
            25 => Request::SetConfig,
            35 => Request::VringKick,
            code => Request::Unknown(code),
        }
    }

    /// The header word the request is encoded as.
    pub fn code(self) -> u32 {
        match self {
            Request::GetFeatures => 1,
            Request::SetFeatures => 2,
            Request::SetOwner => 3,
            Request::ResetOwner => 4,
            Request::SetMemTable => 5,
            Request::SetVringNum => 8,
            Request::SetVringAddr => 9,
            Request::SetVringBase => 10,
            Request::GetVringBase => 11,
            Request::SetVringKick => 12,
            Request::SetVringCall => 13,
            Request::GetProtocolFeatures => 15,
            Request::SetProtocolFeatures => 16,
            Request::GetQueueNum => 17,
            Request::SetVringEnable => 18,
            Request::GetConfig => 24,
            Request::SetConfig => 25,
            Request::VringKick => 35,
            Request::Unknown(code) => code,
        }
    }

    /// Whether the request introduces a descriptor, which travels beside the
    /// header as a control message.
    pub fn carries_descriptor(self) -> bool {
        matches!(self, Request::SetVringKick | Request::SetVringCall)
    }

    /// Whether the device answers this request with one.
    pub fn expects_reply(self) -> bool {
        matches!(
            self,
            Request::GetFeatures
                | Request::GetVringBase
                | Request::GetProtocolFeatures
                | Request::GetQueueNum
                | Request::GetConfig
        )
    }
}

/// The three words every message starts with.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Header {
    /// The request, with its version.
    pub request: u32,
    /// The flags word.
    pub flags: u32,
    /// The payload's length.
    pub size: u32,
}

impl Header {
    /// The header a request is sent with.
    pub fn new(request: Request, payload_size: usize) -> Self {
        Header {
            request: request.code() & !VERSION_MASK | VERSION,
            flags: 0,
            size: payload_size as u32,
        }
    }

    /// The header a reply is sent with.
    pub fn reply(payload_size: usize) -> Self {
        Header {
            request: VERSION,
            flags: FLAG_REPLY,
            size: payload_size as u32,
        }
    }

    /// The request the header names, with the version bits removed.
    pub fn request(&self) -> Request {
        Request::of(self.request & !VERSION_MASK)
    }

    /// Whether the message is a reply.
    pub fn is_reply(&self) -> bool {
        self.flags & FLAG_REPLY != 0
    }

    /// The bytes the header is sent as.
    pub fn encode(&self) -> [u8; HEADER_SIZE] {
        let mut bytes = [0_u8; HEADER_SIZE];
        bytes[0..4].copy_from_slice(&self.request.to_le_bytes());
        bytes[4..8].copy_from_slice(&self.flags.to_le_bytes());
        bytes[8..12].copy_from_slice(&self.size.to_le_bytes());
        bytes
    }

    /// The header a message's first twelve bytes carry, or `None` when the
    /// message is shorter than a header.
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let bytes: [u8; HEADER_SIZE] = bytes.get(..HEADER_SIZE)?.try_into().ok()?;
        Some(Header {
            request: u32::from_le_bytes(bytes[0..4].try_into().ok()?),
            flags: u32::from_le_bytes(bytes[4..8].try_into().ok()?),
            size: u32::from_le_bytes(bytes[8..12].try_into().ok()?),
        })
    }
}

/// The features the front end offers the guest: everything the device
/// answered except the vhost-user protocol bit, which is not a virtio one.
pub fn guest_features(device_answer: u64) -> u64 {
    device_answer & !VHOST_FEATURE_PROTOCOL
}

/// The vhost-user protocol feature bits the front end negotiates.
pub fn protocol_features() -> u64 {
    PROTOCOL_FEATURE_MULTIPLE_QUEUES
        | PROTOCOL_FEATURE_REPLY_ACK
        | PROTOCOL_FEATURE_SLAVE_REQUEST
        | PROTOCOL_FEATURE_CONFIG
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_request_number_the_device_server_knows_round_trips() {
        for code in [
            1_u32, 2, 3, 4, 5, 8, 9, 10, 11, 12, 13, 15, 16, 17, 18, 24, 25, 35,
        ] {
            let request = Request::of(code);
            assert_ne!(request, Request::Unknown(code));
            assert_eq!(request.code(), code);
        }
        assert_eq!(Request::of(99), Request::Unknown(99));
        assert_eq!(Request::Unknown(99).code(), 99);
    }

    #[test]
    fn a_header_round_trips_and_carries_the_version() {
        let header = Header::new(Request::SetVringNum, 8);
        assert_eq!(Header::decode(&header.encode()), Some(header));
        assert_eq!(header.request & VERSION_MASK, VERSION);
        assert_eq!(header.request(), Request::SetVringNum);
        assert!(!header.is_reply());
        assert_eq!(header.size, 8);
    }

    #[test]
    fn a_short_message_carries_no_header() {
        assert_eq!(Header::decode(&[0; HEADER_SIZE - 1]), None);
    }

    #[test]
    fn the_reply_flag_is_the_one_the_device_server_reads() {
        let reply = Header::reply(4);
        assert!(reply.is_reply());
        assert_eq!(reply.encode()[4], FLAG_REPLY as u8);
    }

    #[test]
    fn the_kick_and_call_requests_carry_a_descriptor() {
        assert!(Request::SetVringKick.carries_descriptor());
        assert!(Request::SetVringCall.carries_descriptor());
        assert!(!Request::SetVringNum.carries_descriptor());
        assert!(Request::GetFeatures.expects_reply());
        assert!(!Request::SetFeatures.expects_reply());
    }

    #[test]
    fn the_protocol_bit_never_reaches_the_guest() {
        assert_eq!(
            guest_features((1 << 0) | VHOST_FEATURE_PROTOCOL | VIRTIO_FEATURE_VERSION_1),
            (1 << 0) | VIRTIO_FEATURE_VERSION_1
        );
        assert_eq!(
            protocol_features() & VHOST_FEATURE_PROTOCOL,
            0,
            "a protocol feature must not name the protocol bit"
        );
    }
}
