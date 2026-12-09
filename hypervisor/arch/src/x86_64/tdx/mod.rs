// Copyright © 2021 Intel Corporation
//
// SPDX-License-Identifier: Apache-2.0
use crate::GuestMemoryMmap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use thiserror::Error;
use vm_memory::{ByteValued, Bytes, GuestAddress, GuestMemoryError};

#[derive(Error, Debug)]
pub enum TdvfError {
    #[error("Failed read TDVF descriptor: {0}")]
    ReadDescriptor(#[source] std::io::Error),
    #[error("Failed read TDVF descriptor offset: {0}")]
    ReadDescriptorOffset(#[source] std::io::Error),
    #[error("Invalid descriptor signature")]
    InvalidDescriptorSignature,
    #[error("Invalid descriptor size")]
    InvalidDescriptorSize,
    #[error("Invalid descriptor version")]
    InvalidDescriptorVersion,
    #[error("Invalid TDVF descriptor offset")]
    InvalidDescriptorOffset,
    #[error("Invalid OVMF GUID table")]
    InvalidOvmfTable,
    #[error("TDVF metadata offset is missing from the OVMF GUID table")]
    MissingTdvfMetadata,
    #[error("Invalid TDVF section type {0}")]
    InvalidSectionType(u32),
    #[error("Invalid TDVF section bounds or alignment")]
    InvalidSection,
    #[error("TDVF metadata does not contain a TD_HOB section")]
    MissingTdvfHob,
    #[error("Failed to write HOB details to guest memory: {0}")]
    GuestMemoryWriteHob(#[source] GuestMemoryError),
}

// TDVF_DESCRIPTOR
#[repr(C, packed)]
#[derive(Default)]
pub struct TdvfDescriptor {
    signature: [u8; 4],
    length: u32,
    version: u32,
    num_sections: u32, // NumberOfSectionEntry
}

// TDVF_SECTION
#[repr(C, packed)]
#[derive(Clone, Copy, Default, Debug)]
pub struct TdvfSection {
    pub data_offset: u32,
    pub data_size: u32, // RawDataSize
    pub address: u64,   // MemoryAddress
    pub size: u64,      // MemoryDataSize
    pub r#type: TdvfSectionType,
    pub attributes: u32,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug)]
pub enum TdvfSectionType {
    Bfv,
    Cfv,
    TdHob,
    TempMem,
    PermMem,
    Payload,
    PayloadParam,
    Reserved = 0xffffffff,
}

impl Default for TdvfSectionType {
    fn default() -> Self {
        TdvfSectionType::Reserved
    }
}

// UEFI GUID bytes are stored in little-endian field order in the OVMF table.
const OVMF_TABLE_FOOTER_GUID: [u8; 16] = [
    0xde, 0x82, 0xb5, 0x96, 0xb2, 0x1f, 0xf7, 0x45, 0xba, 0xea, 0xa3, 0x66, 0xc5, 0x5a, 0x08, 0x2d,
];
const TDX_METADATA_OFFSET_GUID: [u8; 16] = [
    0x35, 0x65, 0x7a, 0xe4, 0x4a, 0x98, 0x98, 0x47, 0x86, 0x5e, 0x46, 0x85, 0xa7, 0xbf, 0x8e, 0xc2,
];

fn tdvf_descriptor_offset(file: &mut File, file_size: u64) -> Result<u64, TdvfError> {
    if file_size < 0x20 {
        return Err(TdvfError::InvalidDescriptorOffset);
    }

    // Modern OVMF exposes the TDVF metadata offset through its reset-vector
    // GUID table. The value is relative to the end of the firmware image.
    if file_size >= 50 {
        file.seek(SeekFrom::Start(file_size - 48))
            .map_err(TdvfError::ReadDescriptorOffset)?;
        let mut footer = [0; 16];
        file.read_exact(&mut footer)
            .map_err(TdvfError::ReadDescriptorOffset)?;
        if footer == OVMF_TABLE_FOOTER_GUID {
            file.seek(SeekFrom::Start(file_size - 50))
                .map_err(TdvfError::ReadDescriptorOffset)?;
            let mut size = [0; 2];
            file.read_exact(&mut size)
                .map_err(TdvfError::ReadDescriptorOffset)?;
            let table_size = u16::from_le_bytes(size) as u64;
            if table_size < 18 || table_size - 18 > file_size - 50 {
                return Err(TdvfError::InvalidOvmfTable);
            }
            let mut table = vec![0; (table_size - 18) as usize];
            file.seek(SeekFrom::Start(file_size - 50 - table.len() as u64))
                .map_err(TdvfError::ReadDescriptorOffset)?;
            file.read_exact(&mut table)
                .map_err(TdvfError::ReadDescriptorOffset)?;

            // Entries are packed as [data][u16 length][GUID] and traversed
            // backwards from the table footer, as in QEMU's OVMF parser.
            let mut end = table.len();
            while end >= 18 {
                let entry_size = u16::from_le_bytes([table[end - 18], table[end - 17]]) as usize;
                if entry_size < 18 || entry_size > end {
                    return Err(TdvfError::InvalidOvmfTable);
                }
                let start = end - entry_size;
                if table[end - 16..end] == TDX_METADATA_OFFSET_GUID {
                    if entry_size != 22 {
                        return Err(TdvfError::InvalidOvmfTable);
                    }
                    let relative_offset =
                        u32::from_le_bytes(table[start..start + 4].try_into().unwrap()) as u64;
                    let offset = file_size
                        .checked_sub(relative_offset)
                        .ok_or(TdvfError::InvalidDescriptorOffset)?;
                    if offset > file_size - 16 {
                        return Err(TdvfError::InvalidDescriptorOffset);
                    }
                    return Ok(offset);
                }
                end = start;
            }
            return Err(TdvfError::MissingTdvfMetadata);
        }
    }

    // Legacy TDVF images placed an absolute 32-bit metadata offset directly
    // 32 bytes from the end of the image. Keep supporting those images.
    file.seek(SeekFrom::Start(file_size - 0x20))
        .map_err(TdvfError::ReadDescriptorOffset)?;
    let mut offset = [0; 4];
    file.read_exact(&mut offset)
        .map_err(TdvfError::ReadDescriptorOffset)?;
    let offset = u32::from_le_bytes(offset) as u64;
    if offset > file_size - 16 {
        return Err(TdvfError::InvalidDescriptorOffset);
    }
    Ok(offset)
}

pub fn parse_tdvf_sections(file: &mut File) -> Result<Vec<TdvfSection>, TdvfError> {
    let file_size = file.metadata().map_err(TdvfError::ReadDescriptor)?.len();
    let descriptor_offset = tdvf_descriptor_offset(file, file_size)?;

    file.seek(SeekFrom::Start(descriptor_offset))
        .map_err(TdvfError::ReadDescriptor)?;

    let mut raw = [0u8; 16];
    file.read_exact(&mut raw)
        .map_err(TdvfError::ReadDescriptor)?;
    let descriptor = TdvfDescriptor {
        signature: raw[..4].try_into().unwrap(),
        length: u32::from_le_bytes(raw[4..8].try_into().unwrap()),
        version: u32::from_le_bytes(raw[8..12].try_into().unwrap()),
        num_sections: u32::from_le_bytes(raw[12..16].try_into().unwrap()),
    };

    if &descriptor.signature != b"TDVF" {
        return Err(TdvfError::InvalidDescriptorSignature);
    }

    let expected_size = u64::from(descriptor.num_sections)
        .checked_mul(std::mem::size_of::<TdvfSection>() as u64)
        .and_then(|size| size.checked_add(std::mem::size_of::<TdvfDescriptor>() as u64))
        .ok_or(TdvfError::InvalidDescriptorSize)?;
    if descriptor.num_sections == 0
        || u64::from(descriptor.length) != expected_size
        || expected_size > file_size - descriptor_offset
    {
        return Err(TdvfError::InvalidDescriptorSize);
    }

    if descriptor.version != 1 {
        return Err(TdvfError::InvalidDescriptorVersion);
    }

    let mut sections = Vec::with_capacity(descriptor.num_sections as usize);
    for _ in 0..descriptor.num_sections {
        // Decode bytes rather than reading directly into a Rust enum: an
        // unknown on-disk discriminant must not create an invalid enum value.
        let mut raw = [0u8; 32];
        file.read_exact(&mut raw)
            .map_err(TdvfError::ReadDescriptor)?;
        let kind = u32::from_le_bytes(raw[24..28].try_into().unwrap());
        let section = TdvfSection {
            data_offset: u32::from_le_bytes(raw[0..4].try_into().unwrap()),
            data_size: u32::from_le_bytes(raw[4..8].try_into().unwrap()),
            address: u64::from_le_bytes(raw[8..16].try_into().unwrap()),
            size: u64::from_le_bytes(raw[16..24].try_into().unwrap()),
            r#type: match kind {
                0 => TdvfSectionType::Bfv,
                1 => TdvfSectionType::Cfv,
                2 => TdvfSectionType::TdHob,
                3 => TdvfSectionType::TempMem,
                4 => TdvfSectionType::PermMem,
                5 => TdvfSectionType::Payload,
                6 => TdvfSectionType::PayloadParam,
                0xffff_ffff => TdvfSectionType::Reserved,
                _ => return Err(TdvfError::InvalidSectionType(kind)),
            },
            attributes: u32::from_le_bytes(raw[28..32].try_into().unwrap()),
        };
        if section.size == 0
            || section.size < u64::from(section.data_size)
            || section.address % 4096 != 0
            || section.size % 4096 != 0
            || section.address.checked_add(section.size).is_none()
            || u64::from(section.data_offset) + u64::from(section.data_size) > file_size
        {
            return Err(TdvfError::InvalidSection);
        }
        sections.push(section);
    }

    if !sections
        .iter()
        .any(|section| matches!(section.r#type, TdvfSectionType::TdHob))
    {
        return Err(TdvfError::MissingTdvfHob);
    }

    Ok(sections)
}

#[repr(u16)]
#[derive(Copy, Clone, Debug)]
enum HobType {
    Handoff = 0x1,
    ResourceDescriptor = 0x3,
    GuidExtension = 0x4,
    Unused = 0xfffe,
    EndOfHobList = 0xffff,
}

impl Default for HobType {
    fn default() -> Self {
        HobType::Unused
    }
}

#[repr(C)]
#[derive(Copy, Clone, Default, Debug)]
struct HobHeader {
    r#type: HobType,
    length: u16,
    reserved: u32,
}

#[repr(C)]
#[derive(Copy, Clone, Default, Debug)]
struct HobHandoffInfoTable {
    header: HobHeader,
    version: u32,
    boot_mode: u32,
    efi_memory_top: u64,
    efi_memory_bottom: u64,
    efi_free_memory_top: u64,
    efi_free_memory_bottom: u64,
    efi_end_of_hob_list: u64,
}

#[repr(C)]
#[derive(Copy, Clone, Default, Debug)]
struct EfiGuid {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [u8; 8],
}

#[repr(C)]
#[derive(Copy, Clone, Default, Debug)]
struct HobResourceDescriptor {
    header: HobHeader,
    owner: EfiGuid,
    resource_type: u32,
    resource_attribute: u32,
    physical_start: u64,
    resource_length: u64,
}

#[repr(C)]
#[derive(Copy, Clone, Default, Debug)]
struct HobGuidType {
    header: HobHeader,
    name: EfiGuid,
}

#[repr(u32)]
#[derive(Clone, Copy, Debug)]
pub enum PayloadImageType {
    ExecutablePayload,
    BzImage,
    RawVmLinux,
}

impl Default for PayloadImageType {
    fn default() -> Self {
        PayloadImageType::ExecutablePayload
    }
}

#[repr(C)]
#[derive(Copy, Clone, Default, Debug)]
pub struct PayloadInfo {
    pub image_type: PayloadImageType,
    pub entry_point: u64,
}

#[repr(C)]
#[derive(Copy, Clone, Default, Debug)]
struct TdPayload {
    guid_type: HobGuidType,
    payload_info: PayloadInfo,
}

// SAFETY: These data structures only contain a series of integers
unsafe impl ByteValued for HobHeader {}
unsafe impl ByteValued for HobHandoffInfoTable {}
unsafe impl ByteValued for HobResourceDescriptor {}
unsafe impl ByteValued for HobGuidType {}
unsafe impl ByteValued for PayloadInfo {}
unsafe impl ByteValued for TdPayload {}

pub struct TdHob {
    start_offset: u64,
    current_offset: u64,
}

fn align_hob(v: u64) -> u64 {
    (v + 7) / 8 * 8
}

impl TdHob {
    fn update_offset<T>(&mut self) {
        self.current_offset = align_hob(self.current_offset + std::mem::size_of::<T>() as u64)
    }

    pub fn start(offset: u64) -> TdHob {
        // Leave a gap to place the HandoffTable at the start as it can only be filled in later
        let mut hob = TdHob {
            start_offset: offset,
            current_offset: offset,
        };
        hob.update_offset::<HobHandoffInfoTable>();
        hob
    }

    pub fn finish(&mut self, mem: &GuestMemoryMmap) -> Result<(), TdvfError> {
        // Write end
        let end = HobHeader {
            r#type: HobType::EndOfHobList,
            length: std::mem::size_of::<HobHeader>() as u16,
            reserved: 0,
        };
        info!("Writing HOB end {:x} {:x?}", self.current_offset, end);
        mem.write_obj(end, GuestAddress(self.current_offset))
            .map_err(TdvfError::GuestMemoryWriteHob)?;
        self.update_offset::<HobHeader>();

        // Write handoff, delayed as it needs end of HOB list
        let efi_end_of_hob_list = self.current_offset;
        let handoff = HobHandoffInfoTable {
            header: HobHeader {
                r#type: HobType::Handoff,
                length: std::mem::size_of::<HobHandoffInfoTable>() as u16,
                reserved: 0,
            },
            version: 0x9,
            boot_mode: 0,
            efi_memory_top: 0,
            efi_memory_bottom: 0,
            efi_free_memory_top: 0,
            efi_free_memory_bottom: 0,
            efi_end_of_hob_list,
        };
        info!("Writing HOB start {:x} {:x?}", self.start_offset, handoff);
        mem.write_obj(handoff, GuestAddress(self.start_offset))
            .map_err(TdvfError::GuestMemoryWriteHob)
    }

    pub fn add_resource(
        &mut self,
        mem: &GuestMemoryMmap,
        physical_start: u64,
        resource_length: u64,
        resource_type: u32,
        resource_attribute: u32,
    ) -> Result<(), TdvfError> {
        let resource_descriptor = HobResourceDescriptor {
            header: HobHeader {
                r#type: HobType::ResourceDescriptor,
                length: std::mem::size_of::<HobResourceDescriptor>() as u16,
                reserved: 0,
            },
            owner: EfiGuid::default(),
            resource_type,
            resource_attribute,
            physical_start,
            resource_length,
        };
        info!(
            "Writing HOB resource {:x} {:x?}",
            self.current_offset, resource_descriptor
        );
        mem.write_obj(resource_descriptor, GuestAddress(self.current_offset))
            .map_err(TdvfError::GuestMemoryWriteHob)?;
        self.update_offset::<HobResourceDescriptor>();
        Ok(())
    }

    pub fn add_memory_resource(
        &mut self,
        mem: &GuestMemoryMmap,
        physical_start: u64,
        resource_length: u64,
        unaccepted: bool,
    ) -> Result<(), TdvfError> {
        self.add_resource(
            mem,
            physical_start,
            resource_length,
            if unaccepted {
                0x7 /* EFI_RESOURCE_MEMORY_UNACCEPTED */
            } else {
                0 /* EFI_RESOURCE_SYSTEM_MEMORY */
            },
            // Both private and unaccepted TDVF RAM carry PRESENT,
            // INITIALIZED and TESTED attributes (as in QEMU's TDVF HOB).
            0x7,
        )
    }

    pub fn add_mmio_resource(
        &mut self,
        mem: &GuestMemoryMmap,
        physical_start: u64,
        resource_length: u64,
    ) -> Result<(), TdvfError> {
        self.add_resource(
            mem,
            physical_start,
            resource_length,
            0x1, /* EFI_RESOURCE_MEMORY_MAPPED_IO */
            /*
             * EFI_RESOURCE_ATTRIBUTE_PRESENT | EFI_RESOURCE_ATTRIBUTE_INITIALIZED | EFI_RESOURCE_ATTRIBUTE_UNCACHEABLE
             */
            0x403,
        )
    }

    pub fn add_acpi_table(
        &mut self,
        mem: &GuestMemoryMmap,
        table_content: &[u8],
    ) -> Result<(), TdvfError> {
        // We already know the HobGuidType size is 8 bytes multiple, but we
        // need the total size to be 8 bytes multiple. That is why the ACPI
        // table size must be 8 bytes multiple as well.
        let length = std::mem::size_of::<HobGuidType>() as u16
            + align_hob(table_content.len() as u64) as u16;
        let hob_guid_type = HobGuidType {
            header: HobHeader {
                r#type: HobType::GuidExtension,
                length,
                reserved: 0,
            },
            // ACPI_TABLE_HOB_GUID
            // 0x6a0c5870, 0xd4ed, 0x44f4, {0xa1, 0x35, 0xdd, 0x23, 0x8b, 0x6f, 0xc, 0x8d }
            name: EfiGuid {
                data1: 0x6a0c_5870,
                data2: 0xd4ed,
                data3: 0x44f4,
                data4: [0xa1, 0x35, 0xdd, 0x23, 0x8b, 0x6f, 0xc, 0x8d],
            },
        };
        info!(
            "Writing HOB ACPI table {:x} {:x?} {:x?}",
            self.current_offset, hob_guid_type, table_content
        );
        mem.write_obj(hob_guid_type, GuestAddress(self.current_offset))
            .map_err(TdvfError::GuestMemoryWriteHob)?;
        let current_offset = self.current_offset + std::mem::size_of::<HobGuidType>() as u64;

        // In case the table is quite large, let's make sure we can handle
        // retrying until everything has been correctly copied.
        let mut offset: usize = 0;
        loop {
            let bytes_written = mem
                .write(
                    &table_content[offset..],
                    GuestAddress(current_offset + offset as u64),
                )
                .map_err(TdvfError::GuestMemoryWriteHob)?;
            offset += bytes_written;
            if offset >= table_content.len() {
                break;
            }
        }
        self.current_offset += length as u64;

        Ok(())
    }

    pub fn add_payload(
        &mut self,
        mem: &GuestMemoryMmap,
        payload_info: PayloadInfo,
    ) -> Result<(), TdvfError> {
        let payload = TdPayload {
            guid_type: HobGuidType {
                header: HobHeader {
                    r#type: HobType::GuidExtension,
                    length: std::mem::size_of::<TdPayload>() as u16,
                    reserved: 0,
                },
                // HOB_PAYLOAD_INFO_GUID
                // 0xb96fa412, 0x461f, 0x4be3, {0x8c, 0xd, 0xad, 0x80, 0x5a, 0x49, 0x7a, 0xc0
                name: EfiGuid {
                    data1: 0xb96f_a412,
                    data2: 0x461f,
                    data3: 0x4be3,
                    data4: [0x8c, 0xd, 0xad, 0x80, 0x5a, 0x49, 0x7a, 0xc0],
                },
            },
            payload_info,
        };
        info!(
            "Writing HOB TD_PAYLOAD {:x} {:x?}",
            self.current_offset, payload
        );
        mem.write_obj(payload, GuestAddress(self.current_offset))
            .map_err(TdvfError::GuestMemoryWriteHob)?;
        self.update_offset::<TdPayload>();

        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tdvf_fixture(ovmf_table: bool) -> Vec<u8> {
        let mut bytes = vec![0u8; 8192];
        let offset = 0x400;
        bytes[offset..offset + 4].copy_from_slice(b"TDVF");
        bytes[offset + 4..offset + 8].copy_from_slice(&80u32.to_le_bytes());
        bytes[offset + 8..offset + 12].copy_from_slice(&1u32.to_le_bytes());
        bytes[offset + 12..offset + 16].copy_from_slice(&2u32.to_le_bytes());
        let section = offset + 16;
        bytes[section..section + 4].copy_from_slice(&0x100u32.to_le_bytes());
        bytes[section + 4..section + 8].copy_from_slice(&0x1000u32.to_le_bytes());
        bytes[section + 8..section + 16].copy_from_slice(&0x100000u64.to_le_bytes());
        bytes[section + 16..section + 24].copy_from_slice(&0x1000u64.to_le_bytes());
        bytes[section + 28..section + 32].copy_from_slice(&1u32.to_le_bytes());
        let hob = section + 32;
        bytes[hob + 8..hob + 16].copy_from_slice(&0x200000u64.to_le_bytes());
        bytes[hob + 16..hob + 24].copy_from_slice(&0x1000u64.to_le_bytes());
        bytes[hob + 24..hob + 28].copy_from_slice(&2u32.to_le_bytes());

        let len = bytes.len();
        if ovmf_table {
            let start = len - 50 - 22;
            bytes[start..start + 4].copy_from_slice(&((len - offset) as u32).to_le_bytes());
            bytes[start + 4..start + 6].copy_from_slice(&22u16.to_le_bytes());
            bytes[start + 6..start + 22].copy_from_slice(&TDX_METADATA_OFFSET_GUID);
            bytes[len - 50..len - 48].copy_from_slice(&40u16.to_le_bytes());
            bytes[len - 48..len - 32].copy_from_slice(&OVMF_TABLE_FOOTER_GUID);
        } else {
            bytes[len - 32..len - 28].copy_from_slice(&(offset as u32).to_le_bytes());
        }
        bytes
    }

    fn fixture_file(bytes: &[u8]) -> File {
        let path = std::env::temp_dir().join(format!(
            "tdvf-parser-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::write(&path, bytes).unwrap();
        let file = File::open(&path).unwrap();
        std::fs::remove_file(path).unwrap();
        file
    }

    #[test]
    fn parse_legacy_tdvf_offset() {
        let mut f = fixture_file(&tdvf_fixture(false));
        let sections = parse_tdvf_sections(&mut f).unwrap();
        assert_eq!(sections.len(), 2);
        let address = sections[0].address;
        assert_eq!(address, 0x100000);
    }

    #[test]
    fn parse_ovmf_guid_table_offset() {
        let mut f = fixture_file(&tdvf_fixture(true));
        let sections = parse_tdvf_sections(&mut f).unwrap();
        assert_eq!(sections.len(), 2);
        assert!(matches!(sections[0].r#type, TdvfSectionType::Bfv));
    }

    #[test]
    fn reject_invalid_section_type() {
        let mut bytes = tdvf_fixture(true);
        bytes[0x400 + 16 + 24..0x400 + 16 + 28].copy_from_slice(&7u32.to_le_bytes());
        let mut f = fixture_file(&bytes);
        assert!(matches!(
            parse_tdvf_sections(&mut f),
            Err(TdvfError::InvalidSectionType(7))
        ));
    }

    #[test]
    fn reject_missing_hob_section() {
        let mut bytes = tdvf_fixture(true);
        let hob_kind = 0x400 + 16 + 32 + 24;
        bytes[hob_kind..hob_kind + 4].copy_from_slice(&3u32.to_le_bytes());
        let mut f = fixture_file(&bytes);
        assert!(matches!(
            parse_tdvf_sections(&mut f),
            Err(TdvfError::MissingTdvfHob)
        ));
    }

    #[test]
    fn reject_overflowing_section_address() {
        let mut bytes = tdvf_fixture(true);
        bytes[0x400 + 16 + 8..0x400 + 16 + 16].copy_from_slice(&(u64::MAX - 0xfff).to_le_bytes());
        let mut f = fixture_file(&bytes);
        assert!(matches!(
            parse_tdvf_sections(&mut f),
            Err(TdvfError::InvalidSection)
        ));
    }

    #[test]
    fn reject_invalid_ovmf_table_size() {
        let mut bytes = tdvf_fixture(true);
        let len = bytes.len();
        bytes[len - 50..len - 48].copy_from_slice(&17u16.to_le_bytes());
        let mut f = fixture_file(&bytes);
        assert!(matches!(
            parse_tdvf_sections(&mut f),
            Err(TdvfError::InvalidOvmfTable)
        ));
    }

    #[test]
    #[ignore]
    fn test_parse_tdvf_sections() {
        let mut f = std::fs::File::open("tdvf.fd").unwrap();
        let sections = parse_tdvf_sections(&mut f).unwrap();
        for section in sections {
            eprintln!("{:x?}", section)
        }
    }
}
