//! Windows Cryptographic and Process Handle Utilities.
//! Provides DPAPI, AES-256-GCM (BCrypt), and lock-free locked file reading via handle duplication.

use std::collections::{HashMap, HashSet};
use std::ffi::c_void;
use std::fs;
use std::path::Path;
use std::ptr::{null, null_mut};

use windows_sys::Win32::Foundation::{
    CloseHandle, DuplicateHandle, GetLastError, DUPLICATE_SAME_ACCESS, HANDLE, INVALID_HANDLE_VALUE,
};
use windows_sys::Win32::Security::Cryptography::{
    BCryptCloseAlgorithmProvider, BCryptDecrypt, BCryptDestroyKey, BCryptGenerateSymmetricKey,
    BCryptOpenAlgorithmProvider, BCryptSetProperty, CryptProtectData, CryptUnprotectData,
    BCRYPT_ALG_HANDLE, BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO, BCRYPT_KEY_HANDLE,
    CRYPT_INTEGER_BLOB,
};
use windows_sys::Win32::Storage::FileSystem::{
    GetFileSizeEx, GetFileType, GetFinalPathNameByHandleW, SetFilePointer, FILE_BEGIN,
    FILE_TYPE_DISK,
};
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS,
};
use windows_sys::Win32::System::Threading::{
    GetCurrentProcess, OpenProcess, PROCESS_DUP_HANDLE,
};

#[link(name = "kernel32")]
extern "system" {
    fn LocalFree(hmem: *mut c_void) -> *mut c_void;
    fn ReadFile(
        hfile: HANDLE,
        lpbuffer: *mut u8,
        nnumberofbytestoread: u32,
        lpnumberofbytesread: *mut u32,
        lpoverlapped: *mut c_void,
    ) -> i32;
}

const STATUS_INFO_LENGTH_MISMATCH: u32 = 0xC0000004;
const SYSTEM_EXTENDED_HANDLE_INFORMATION: u32 = 64;

#[repr(C)]
#[derive(Clone, Copy)]
struct SystemHandleTableEntryInfoEx {
    object: *mut c_void,
    unique_process_id: usize,
    handle_value: usize,
    granted_access: u32,
    creator_back_trace_index: u16,
    object_type_index: u16,
    handle_attributes: u32,
    reserved: u32,
}

#[link(name = "ntdll")]
extern "system" {
    fn NtQuerySystemInformation(
        system_information_class: u32,
        system_information: *mut c_void,
        system_information_length: u32,
        return_length: *mut u32,
    ) -> i32;
}

fn to_wide_null(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

/// Encrypts byte data using the current Windows user's DPAPI.
pub fn dpapi_encrypt(data: &[u8]) -> Option<Vec<u8>> {
    let mut blob_in = CRYPT_INTEGER_BLOB {
        cbData: data.len() as u32,
        pbData: data.as_ptr() as *mut u8,
    };
    let mut blob_out = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: null_mut(),
    };
    let desc = to_wide_null("ClaudeUsageSecret");
    unsafe {
        if CryptProtectData(
            &mut blob_in,
            desc.as_ptr(),
            null(),
            null_mut(),
            null_mut(),
            0,
            &mut blob_out,
        ) != 0
        {
            let out = std::slice::from_raw_parts(blob_out.pbData, blob_out.cbData as usize).to_vec();
            LocalFree(blob_out.pbData as *mut c_void);
            return Some(out);
        }
    }
    None
}

/// Decrypts DPAPI-encrypted byte data.
pub fn dpapi_decrypt(cipher: &[u8]) -> Option<Vec<u8>> {
    let mut blob_in = CRYPT_INTEGER_BLOB {
        cbData: cipher.len() as u32,
        pbData: cipher.as_ptr() as *mut u8,
    };
    let mut blob_out = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: null_mut(),
    };
    unsafe {
        if CryptUnprotectData(
            &mut blob_in,
            null_mut(),
            null(),
            null_mut(),
            null_mut(),
            0,
            &mut blob_out,
        ) != 0
        {
            let out = std::slice::from_raw_parts(blob_out.pbData, blob_out.cbData as usize).to_vec();
            LocalFree(blob_out.pbData as *mut c_void);
            return Some(out);
        }
    }
    None
}

/// Decrypts AES-256-GCM using native Windows CNG (bcrypt.dll).
pub fn decrypt_aes_gcm(
    key: &[u8],
    nonce: &[u8],
    ciphertext: &[u8],
    tag: &[u8],
) -> Option<Vec<u8>> {
    unsafe {
        let mut h_alg: BCRYPT_ALG_HANDLE = null_mut();
        let alg_id = to_wide_null("AES");
        if BCryptOpenAlgorithmProvider(&mut h_alg, alg_id.as_ptr(), null(), 0) != 0 {
            return None;
        }

        let prop_name = to_wide_null("ChainingMode");
        let prop_val = to_wide_null("ChainingModeGCM");
        let prop_val_bytes =
            std::slice::from_raw_parts(prop_val.as_ptr() as *const u8, prop_val.len() * 2);

        if BCryptSetProperty(
            h_alg,
            prop_name.as_ptr(),
            prop_val_bytes.as_ptr(),
            prop_val_bytes.len() as u32,
            0,
        ) != 0
        {
            BCryptCloseAlgorithmProvider(h_alg, 0);
            return None;
        }

        let mut h_key: BCRYPT_KEY_HANDLE = null_mut();
        if BCryptGenerateSymmetricKey(
            h_alg,
            &mut h_key,
            null_mut(),
            0,
            key.as_ptr(),
            key.len() as u32,
            0,
        ) != 0
        {
            BCryptCloseAlgorithmProvider(h_alg, 0);
            return None;
        }

        let mut info = BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO {
            cbSize: std::mem::size_of::<BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO>() as u32,
            dwInfoVersion: 1,
            pbNonce: nonce.as_ptr() as *mut u8,
            cbNonce: nonce.len() as u32,
            pbAuthData: null_mut(),
            cbAuthData: 0,
            pbTag: tag.as_ptr() as *mut u8,
            cbTag: tag.len() as u32,
            pbMacContext: null_mut(),
            cbMacContext: 0,
            cbAAD: 0,
            cbData: 0,
            dwFlags: 0,
        };

        let mut out = vec![0u8; ciphertext.len()];
        let mut bytes_done: u32 = 0;

        let status = BCryptDecrypt(
            h_key,
            ciphertext.as_ptr(),
            ciphertext.len() as u32,
            &mut info as *mut _ as *mut c_void,
            null_mut(),
            0,
            out.as_mut_ptr(),
            out.len() as u32,
            &mut bytes_done,
            0,
        );

        BCryptDestroyKey(h_key);
        BCryptCloseAlgorithmProvider(h_alg, 0);

        if status == 0 {
            out.truncate(bytes_done as usize);
            Some(out)
        } else {
            None
        }
    }
}

/// Decrypts a Chromium / Electron cookie `encrypted_value` blob.
pub fn decrypt_chromium_cookie_value(enc_val: &[u8], master_key: &[u8]) -> Option<String> {
    if enc_val.is_empty() {
        return None;
    }

    let plain_bytes = if enc_val.starts_with(b"v10") || enc_val.starts_with(b"v11") {
        if enc_val.len() < 3 + 12 + 16 {
            return None;
        }
        let nonce = &enc_val[3..15];
        let ciphertext = &enc_val[15..enc_val.len() - 16];
        let tag = &enc_val[enc_val.len() - 16..];
        decrypt_aes_gcm(master_key, nonce, ciphertext, tag)?
    } else {
        dpapi_decrypt(enc_val)?
    };

    // Newer Chromium prepends a 32-byte SHA256 of the host; try both layouts, then scan for sk-ant-.
    for skip in [32usize, 0usize] {
        if plain_bytes.len() > skip {
            if let Ok(s) = std::str::from_utf8(&plain_bytes[skip..]) {
                if s.starts_with("sk-ant") {
                    return Some(s.to_string());
                }
            }
        }
    }

    if let Some(idx) = plain_bytes.windows(7).position(|w| w == b"sk-ant-") {
        if let Ok(s) = std::str::from_utf8(&plain_bytes[idx..]) {
            return Some(s.to_string());
        }
    }

    String::from_utf8(plain_bytes).ok()
}

/// Finds all PIDs running for a given executable image name (case-insensitive, e.g. "claude.exe").
pub fn get_process_pids(image_name: &str) -> Vec<u32> {
    let target = image_name.to_lowercase();
    let mut pids = Vec::new();
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snapshot == INVALID_HANDLE_VALUE {
            return pids;
        }

        let mut entry: PROCESSENTRY32W = std::mem::zeroed();
        entry.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as u32;

        if Process32FirstW(snapshot, &mut entry) != 0 {
            loop {
                let len = entry
                    .szExeFile
                    .iter()
                    .position(|&c| c == 0)
                    .unwrap_or(entry.szExeFile.len());
                let name = String::from_utf16_lossy(&entry.szExeFile[..len]).to_lowercase();
                if name == target {
                    pids.push(entry.th32ProcessID);
                }
                if Process32NextW(snapshot, &mut entry) == 0 {
                    break;
                }
            }
        }
        CloseHandle(snapshot);
    }
    pids
}

/// Duplicates a locked file handle from a running process and reads its full contents.
pub fn read_file_via_handle_duplication(file_target_suffix: &str, pids: &[u32]) -> Option<Vec<u8>> {
    if pids.is_empty() {
        return None;
    }

    let pid_set: HashSet<usize> = pids.iter().map(|&p| p as usize).collect();
    let norm_suffix = file_target_suffix.replace('/', "\\").to_lowercase();

    unsafe {
        let mut size: u32 = 2 * 1024 * 1024;
        let mut buf: Vec<u8> = vec![0u8; size as usize];

        loop {
            let mut needed: u32 = 0;
            let status = NtQuerySystemInformation(
                SYSTEM_EXTENDED_HANDLE_INFORMATION,
                buf.as_mut_ptr() as *mut c_void,
                size,
                &mut needed,
            ) as u32;

            if status == 0 {
                break;
            } else if status == STATUS_INFO_LENGTH_MISMATCH {
                size = needed.max(size.saturating_mul(2)).max(size + 1024 * 1024);
                buf.resize(size as usize, 0);
            } else {
                return None;
            }
        }

        let ptr_size = std::mem::size_of::<usize>();
        let num_handles = *(buf.as_ptr() as *const usize);
        let entries_ptr = buf.as_ptr().add(2 * ptr_size) as *const SystemHandleTableEntryInfoEx;

        let current_proc = GetCurrentProcess();
        let mut proc_handles: HashMap<usize, HANDLE> = HashMap::new();
        let mut result: Option<Vec<u8>> = None;

        for i in 0..num_handles {
            let entry = *entries_ptr.add(i);
            if !pid_set.contains(&entry.unique_process_id) {
                continue;
            }

            let h_proc = *proc_handles
                .entry(entry.unique_process_id)
                .or_insert_with(|| OpenProcess(PROCESS_DUP_HANDLE, 0, entry.unique_process_id as u32));

            if h_proc.is_null() {
                continue;
            }

            let mut h_dup: HANDLE = null_mut();
            let ok = DuplicateHandle(
                h_proc,
                entry.handle_value as HANDLE,
                current_proc,
                &mut h_dup,
                0,
                0,
                DUPLICATE_SAME_ACCESS,
            );
            if ok == 0 || h_dup.is_null() {
                continue;
            }

            // Check FILE_TYPE_DISK first to avoid hanging on pipes/sockets.
            if GetFileType(h_dup) == FILE_TYPE_DISK {
                let mut path_buf = [0u16; 1024];
                let path_len =
                    GetFinalPathNameByHandleW(h_dup, path_buf.as_mut_ptr(), path_buf.len() as u32, 0);
                if path_len > 0 && (path_len as usize) < path_buf.len() {
                    let path = String::from_utf16_lossy(&path_buf[..path_len as usize]).to_lowercase();
                    if path.ends_with(&norm_suffix) {
                        let mut file_size: i64 = 0;
                        if GetFileSizeEx(h_dup, &mut file_size) != 0 && file_size > 0 {
                            SetFilePointer(h_dup, 0, null_mut(), FILE_BEGIN);
                            let mut read_buf = vec![0u8; file_size as usize];
                            let mut bytes_read: u32 = 0;
                            if ReadFile(
                                h_dup,
                                read_buf.as_mut_ptr(),
                                file_size as u32,
                                &mut bytes_read,
                                null_mut(),
                            ) != 0
                            {
                                read_buf.truncate(bytes_read as usize);
                                result = Some(read_buf);
                                CloseHandle(h_dup);
                                break;
                            }
                        }
                    }
                }
            }
            CloseHandle(h_dup);
        }

        for h in proc_handles.into_values() {
            if !h.is_null() {
                CloseHandle(h);
            }
        }
        let _ = GetLastError();
        result
    }
}

/// Safely reads file contents, falling back to handle duplication if the file is locked.
pub fn read_file_safely(file_path: &Path, associated_process_name: Option<&str>) -> Result<Vec<u8>, String> {
    match fs::read(file_path) {
        Ok(data) => Ok(data),
        Err(e) => {
            if let Some(proc_name) = associated_process_name {
                if let Some(file_name) = file_path.file_name().and_then(|s| s.to_str()) {
                    let pids = get_process_pids(proc_name);
                    if let Some(data) = read_file_via_handle_duplication(file_name, &pids) {
                        return Ok(data);
                    }
                }
            }
            Err(e.to_string())
        }
    }
}
