//! Descriptors no code may close: the split core's channels to netops.
//!
//! On 2026-12-05 a read on the egress-socket channel failed with EBADF and the core lost its
//! sockets until a restart; nothing in the core was found to close the channel, and the test VM
//! did not reproduce it. macOS can guard a descriptor: closing or replacing
//! it raises EXC_GUARD and the kernel ends the process. This Mac keeps no crash report of that,
//! so the core takes the exception itself first and writes where the close came from to its
//! log (stderr, kept by SluiceHelper); the app then starts the core again (`CoreRestartPolicy`).
//! The addresses are symbolized afterwards against the installed binary:
//! `atos -o <image> -l <base> <addresses…>`.

use std::os::fd::RawFd;

/// Guards `fds` against close and dup over them, and reports a violation before the process
/// ends. Returns how many were guarded.
pub fn guard(fds: &[RawFd]) -> usize {
    #[cfg(target_os = "macos")]
    {
        watch_violations();
        fds.iter().filter(|&&fd| sys::guard(fd)).count()
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = fds;
        0
    }
}

#[cfg(target_os = "macos")]
fn watch_violations() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        if let Some(port) = sys::exception_port() {
            let _ = std::thread::Builder::new().name("fd-guard".into()).spawn(move || sys::serve(port));
        }
    });
}

#[cfg(target_os = "macos")]
mod sys {
    use std::os::fd::RawFd;

    type GuardId = u64;
    type MachPort = u32;
    type KernReturn = i32;

    const GUARD_DUP: u32 = 1 << 0;
    const GUARD_CLOSE: u32 = 1 << 1;
    /// Any constant: a guard only has to differ from no guard.
    const GUARD_ID: GuardId = 0x534c_5549_4345;

    const MACH_PORT_RIGHT_RECEIVE: u32 = 1;
    const MACH_MSG_TYPE_MAKE_SEND: u32 = 20;
    const MACH_RCV_MSG: i32 = 2;
    const MACH_SEND_MSG: i32 = 1;
    const EXC_MASK_GUARD: u32 = 1 << 12;
    const EXCEPTION_DEFAULT: i32 = 1;
    const MACH_EXCEPTION_CODES: i32 = 0x8000_0000u32 as i32;
    #[cfg(target_arch = "aarch64")]
    const THREAD_STATE_NONE: i32 = 5;
    #[cfg(not(target_arch = "aarch64"))]
    const THREAD_STATE_NONE: i32 = 13;
    const KERN_FAILURE: KernReturn = 5;
    const GUARD_TYPE_FD: u64 = 2;

    extern "C" {
        fn change_fdguard_np(
            fd: libc::c_int,
            guard: *const GuardId,
            flags: u32,
            new_guard: *const GuardId,
            new_flags: u32,
            fdflags: *mut libc::c_int,
        ) -> libc::c_int;
        fn mach_task_self() -> MachPort;
        fn mach_port_allocate(task: MachPort, right: u32, name: *mut MachPort) -> KernReturn;
        fn mach_port_insert_right(task: MachPort, name: MachPort, right: MachPort, kind: u32) -> KernReturn;
        fn task_set_exception_ports(task: MachPort, mask: u32, port: MachPort, behavior: i32, flavor: i32) -> KernReturn;
        fn mach_msg(msg: *mut Header, option: i32, send_size: u32, rcv_size: u32, rcv_name: MachPort, timeout: u32, notify: MachPort) -> KernReturn;
        fn thread_get_state(thread: MachPort, flavor: i32, state: *mut u32, count: *mut u32) -> KernReturn;
        fn mach_vm_read_overwrite(task: MachPort, address: u64, size: u64, data: u64, out: *mut u64) -> KernReturn;
    }

    #[repr(C, packed(4))]
    #[derive(Clone, Copy, Default)]
    struct Header {
        bits: u32,
        size: u32,
        remote: MachPort,
        local: MachPort,
        voucher: MachPort,
        id: i32,
    }

    #[repr(C, packed(4))]
    #[derive(Clone, Copy, Default)]
    struct PortDescriptor {
        name: MachPort,
        pad: u32,
        kind: u32,
    }

    /// `mach_exception_raise` with 64-bit codes, and room for the trailer.
    #[repr(C, packed(4))]
    #[derive(Clone, Copy, Default)]
    struct Request {
        header: Header,
        descriptors: u32,
        thread: PortDescriptor,
        task: PortDescriptor,
        ndr: u64,
        exception: i32,
        code_count: u32,
        code: [i64; 2],
        trailer: [u32; 16],
    }

    #[repr(C, packed(4))]
    #[derive(Clone, Copy, Default)]
    struct Reply {
        header: Header,
        ndr: u64,
        result: KernReturn,
    }

    pub fn guard(fd: RawFd) -> bool {
        let mut flags = 0;
        unsafe { change_fdguard_np(fd, std::ptr::null(), 0, &GUARD_ID, GUARD_CLOSE | GUARD_DUP, &mut flags) == 0 }
    }

    pub fn exception_port() -> Option<MachPort> {
        unsafe {
            let task = mach_task_self();
            let mut port = 0;
            if mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &mut port) != 0 {
                return None;
            }
            if mach_port_insert_right(task, port, port, MACH_MSG_TYPE_MAKE_SEND) != 0 {
                return None;
            }
            if task_set_exception_ports(task, EXC_MASK_GUARD, port, EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES, THREAD_STATE_NONE) != 0 {
                return None;
            }
            Some(port)
        }
    }

    pub fn serve(port: MachPort) {
        loop {
            let mut request = Request::default();
            let received = unsafe { mach_msg(&mut request.header, MACH_RCV_MSG, 0, std::mem::size_of::<Request>() as u32, port, 0, 0) };
            if received != 0 {
                continue;
            }
            let code = request.code[0] as u64;
            let thread = request.thread.name;
            let message = if code >> 61 == GUARD_TYPE_FD {
                let what = match (code >> 32) & 0x1fff_ffff {
                    1 => "replaced (dup)".to_string(),
                    2 => "closed".to_string(),
                    4 => "sent".to_string(),
                    f => format!("broken (flavor {f:#x})"),
                };
                format!("error: descriptor guard: code closed a descriptor it does not own: descriptor {} {what}; the core stops. Stack (atos -o <image> -l <base>):\n{}", code & 0xffff_ffff, stack(thread))
            } else {
                format!("error: guard exception {code:#x}; the core stops. Stack:\n{}", stack(thread))
            };
            // Written in one call straight to the descriptor: the thread that broke the guard
            // is stopped wherever it was, possibly holding stderr's lock.
            unsafe { libc::write(2, message.as_ptr().cast(), message.len()) };
            reply(&request);
        }
    }

    /// Hands the exception back unhandled: the kernel then ends the process as it would have.
    fn reply(request: &Request) {
        let header = request.header;
        let mut answer = Reply {
            header: Header {
                bits: header.bits & 0x1f,
                size: std::mem::size_of::<Reply>() as u32,
                remote: header.remote,
                local: 0,
                voucher: 0,
                id: header.id + 100,
            },
            ndr: request.ndr,
            result: KERN_FAILURE,
        };
        unsafe { mach_msg(&mut answer.header, MACH_SEND_MSG, std::mem::size_of::<Reply>() as u32, 0, 0, 0, 0) };
    }

    /// The program counter, the return address and the frame-pointer chain of `thread`, each
    /// with the image it falls in and that image's base; memory is read through the kernel so
    /// a broken chain ends the walk instead of the handler.
    #[cfg(target_arch = "aarch64")]
    fn stack(thread: MachPort) -> String {
        const ARM_THREAD_STATE64: i32 = 6;
        let mut state = [0u32; 68];
        let mut count = state.len() as u32;
        if unsafe { thread_get_state(thread, ARM_THREAD_STATE64, state.as_mut_ptr(), &mut count) } != 0 {
            return "  (thread state unavailable)".into();
        }
        let word = |i: usize| u64::from(state[2 * i]) | (u64::from(state[2 * i + 1]) << 32);
        // x0–x28, then fp, lr, sp, pc. Return addresses from arm64e system code carry a
        // pointer signature in the high bits.
        let strip = |a: u64| a & 0x0000_7fff_ffff_ffff;
        let (mut fp, lr, pc) = (word(29), strip(word(30)), strip(word(32)));
        let mut frames = vec![pc, lr];
        let task = unsafe { mach_task_self() };
        while fp != 0 && frames.len() < 48 {
            let mut pair = [0u64; 2];
            let mut read = 0;
            if unsafe { mach_vm_read_overwrite(task, fp, 16, pair.as_mut_ptr() as u64, &mut read) } != 0 || pair[1] == 0 {
                break;
            }
            frames.push(strip(pair[1]));
            if pair[0] <= fp {
                break;
            }
            fp = pair[0];
        }
        frames.iter().enumerate().map(|(i, &address)| format!("  #{i} {}", describe(address))).collect::<Vec<_>>().join("\n")
    }

    #[cfg(not(target_arch = "aarch64"))]
    fn stack(_: MachPort) -> String {
        "  (stack only recorded on Apple silicon)".into()
    }

    fn describe(address: u64) -> String {
        let mut info: libc::Dl_info = unsafe { std::mem::zeroed() };
        if unsafe { libc::dladdr(address as *const libc::c_void, &mut info) } == 0 {
            return format!("{address:#x}");
        }
        let image = if info.dli_fname.is_null() { String::new() } else { unsafe { std::ffi::CStr::from_ptr(info.dli_fname) }.to_string_lossy().into_owned() };
        let symbol =
            if info.dli_sname.is_null() { String::new() } else { format!(" {}", unsafe { std::ffi::CStr::from_ptr(info.dli_sname) }.to_string_lossy()) };
        format!("{address:#x} {image} base {:#x}{symbol}", info.dli_fbase as u64)
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    /// Runs in a child (this test binary, this test only): a guarded descriptor closed by
    /// another function ends the process, after the handler wrote the close's stack.
    #[test]
    fn closing_a_guarded_descriptor_is_reported_with_its_stack_and_ends_the_process() {
        if std::env::var_os("SLUICE_TEST_FDGUARD_CHILD").is_some() {
            use std::os::fd::IntoRawFd;
            let (a, _b) = std::os::unix::net::UnixStream::pair().unwrap();
            let fd = a.into_raw_fd();
            assert_eq!(super::guard(&[fd]), 1);
            unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) };
            #[inline(never)]
            fn stray_close(fd: i32) {
                unsafe {
                    libc::close(fd);
                }
            }
            stray_close(fd);
            println!("survived");
            return;
        }
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "fdguard::tests::closing_a_guarded_descriptor_is_reported_with_its_stack_and_ends_the_process",
                "--nocapture",
                "--test-threads=1",
            ])
            .env("SLUICE_TEST_FDGUARD_CHILD", "1")
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(!output.status.success() && !stdout.contains("survived"), "the process must end: {stdout}");
        assert!(stderr.contains("descriptor guard") && stderr.contains("closed"), "{stderr}");
        assert!(stderr.contains(" close"), "the stack starts in close(2): {stderr}");
        assert!(stderr.contains("stray_close"), "the stack names the code that closed it: {stderr}");
        assert!(stderr.lines().filter(|l| l.contains("#")).count() >= 3, "{stderr}");
    }
}
