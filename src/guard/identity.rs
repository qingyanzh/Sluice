//! Who a program is: bundle identifier, signing team and the script an interpreter runs.

use super::*;

/// The bundle identifier of the outermost `.app` around `path`, or of the outermost `.xpc`
/// service when there is no app: WebKit's network process (`com.apple.WebKit.Networking`),
/// which loads web content for Safari and Mail, lives in a framework.
/// [`bundle_identifier`], remembered per executable path (PROCESS-BUNDLE rules ask per connection).
pub fn cached_bundle_identifier(path: &str) -> Option<String> {
    static CACHE: std::sync::OnceLock<Mutex<HashMap<String, Option<String>>>> = std::sync::OnceLock::new();
    let cache = CACHE.get_or_init(Default::default);
    if let Some(hit) = cache.lock().get(path) {
        return hit.clone();
    }
    let found = bundle_identifier(path);
    let mut cache = cache.lock();
    if cache.len() > 1024 {
        cache.clear();
    }
    cache.insert(path.to_string(), found.clone());
    found
}

/// The suspect key of a program: its bundle, the script it runs, else its path.
pub(super) fn identity_key(id: &Identity, path: &str) -> String {
    id.bundle.clone().or_else(|| id.script.clone()).unwrap_or_else(|| path.to_string())
}

/// Programs that reach many services by design, and the system: never taken for one service's
/// app (a browser on chatgpt.com is guarded by domain and companion hosts instead).
pub(super) fn never_suspect(path: &str, id: &Identity) -> bool {
    const BROWSERS: &[&str] = &[
        "com.apple.safari",
        "com.apple.webkit.networking",
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.google.chrome.beta",
        "org.chromium.chromium",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta",
        "com.brave.browser",
        "company.thebrowser.browser",
        "company.thebrowser.dia",
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi",
        "org.torproject.torbrowser",
        "app.zen-browser.zen",
        "com.kagi.kagimacos",
        "com.duckduckgo.macos.browser",
        "net.imput.helium",
        "ru.yandex.desktop.yandex-browser",
    ];
    if id.bundle.as_ref().is_some_and(|b| BROWSERS.contains(&b.as_str()) || b.starts_with("dev.sluice.") || b.starts_with("com.apple.")) {
        return true;
    }
    // Sluice's own programs (its extensions live under its Application Support folder).
    if id.exe.starts_with("sluice") || path.contains("/Application Support/Sluice/") {
        return true;
    }
    // Tools a person points at anything; a script they run is judged by the script.
    let tool = interpreter_name(&id.exe);
    if id.script.is_none() && (["curl", "wget", "ssh", "git", "nc"].contains(&tool.as_str()) || INTERPRETERS.contains(&tool.as_str())) {
        return true;
    }
    ["/System/", "/usr/", "/sbin/", "/bin/", "/Library/Apple/"].iter().any(|p| path.starts_with(p)) && id.script.is_none()
}

/// The path a signature belongs to: the outermost app bundle, else the executable.
pub(super) fn signed_path(path: &str) -> String {
    match path.find(".app/") {
        Some(end) => path[..end + 4].to_string(),
        None => path.to_string(),
    }
}

/// The Team ID in a program's code signature (developer-signed code only).
#[cfg(target_os = "macos")]
pub fn team_identifier(path: &str) -> Option<String> {
    use std::ffi::c_void;
    type CFRef = *const c_void;
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFURLCreateFromFileSystemRepresentation(alloc: CFRef, buffer: *const u8, length: isize, is_directory: u8) -> CFRef;
        fn CFRelease(cf: CFRef);
        fn CFDictionaryGetValue(dict: CFRef, key: CFRef) -> CFRef;
        fn CFStringGetCString(string: CFRef, buffer: *mut std::os::raw::c_char, size: isize, encoding: u32) -> u8;
        fn CFGetTypeID(cf: CFRef) -> usize;
        fn CFStringGetTypeID() -> usize;
    }
    #[link(name = "Security", kind = "framework")]
    extern "C" {
        fn SecStaticCodeCreateWithPath(path: CFRef, flags: u32, code: *mut CFRef) -> i32;
        fn SecCodeCopySigningInformation(code: CFRef, flags: u32, information: *mut CFRef) -> i32;
        static kSecCodeInfoTeamIdentifier: CFRef;
    }
    const SIGNING_INFORMATION: u32 = 1 << 1;
    const UTF8: u32 = 0x0800_0100;
    // SAFETY: Core Foundation objects created here are released before returning; the
    // dictionary value is borrowed from `info` and copied out while it is alive.
    unsafe {
        let url = CFURLCreateFromFileSystemRepresentation(std::ptr::null(), path.as_ptr(), path.len() as isize, 0);
        if url.is_null() {
            return None;
        }
        let mut code: CFRef = std::ptr::null();
        let status = SecStaticCodeCreateWithPath(url, 0, &mut code);
        CFRelease(url);
        if status != 0 || code.is_null() {
            return None;
        }
        let mut info: CFRef = std::ptr::null();
        let status = SecCodeCopySigningInformation(code, SIGNING_INFORMATION, &mut info);
        CFRelease(code);
        if status != 0 || info.is_null() {
            return None;
        }
        let value = CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier);
        let mut out = None;
        if !value.is_null() && CFGetTypeID(value) == CFStringGetTypeID() {
            let mut buffer = [0 as std::os::raw::c_char; 64];
            if CFStringGetCString(value, buffer.as_mut_ptr(), buffer.len() as isize, UTF8) != 0 {
                out = Some(std::ffi::CStr::from_ptr(buffer.as_ptr()).to_string_lossy().into_owned()).filter(|t| !t.is_empty());
            }
        }
        CFRelease(info);
        out
    }
}

#[cfg(not(target_os = "macos"))]
pub fn team_identifier(_path: &str) -> Option<String> {
    None
}

/// Programs that run a script named in their arguments.
const INTERPRETERS: &[&str] = &["node", "python", "python3", "ruby", "bun", "deno", "perl", "java", "php"];

/// What an interpreter process runs, as a guard names it: `npm:<package>` for a script
/// inside node_modules, else `script:<file name without extension>`. None for anything else.
/// An executable's name without a version: `python3.12` → `python3`, `ruby3.3` → `ruby`.
pub(super) fn interpreter_name(exe: &str) -> String {
    let exe = exe.to_ascii_lowercase();
    if INTERPRETERS.contains(&exe.as_str()) {
        return exe;
    }
    let base = exe.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
    if INTERPRETERS.contains(&base) {
        base.to_string()
    } else {
        exe.split('.').next().unwrap_or(&exe).to_string()
    }
}

pub fn script_identity(path: &str, pid: i32) -> Option<String> {
    let exe = interpreter_name(path.rsplit('/').next()?);
    if !INTERPRETERS.contains(&exe.as_str()) {
        return None;
    }
    let mut args = process_arguments(pid)?;
    let identity = script_from_arguments(&args)?;
    // A launcher such as `/opt/homebrew/bin/gemini` is a symlink into the package's
    // node_modules: follow it, so the program is its npm package and not `script:gemini`.
    if identity.starts_with("script:") {
        if let Some(i) = args.iter().skip(1).position(|a| !a.starts_with('-') && a.starts_with('/')).map(|i| i + 1) {
            if let Ok(real) = std::fs::canonicalize(&args[i]) {
                args[i] = real.to_string_lossy().into_owned();
                if let Some(resolved) = script_from_arguments(&args).filter(|id| id.starts_with("npm:")) {
                    return Some(resolved);
                }
            }
        }
    }
    Some(identity)
}

pub fn script_from_arguments(args: &[String]) -> Option<String> {
    let file = args.iter().skip(1).find(|a| !a.starts_with('-') && (a.contains('/') || a.contains('.')))?;
    let parts: Vec<&str> = file.split('/').filter(|p| !p.is_empty()).collect();
    if let Some(modules) = parts.iter().rposition(|p| *p == "node_modules") {
        let scope = parts.get(modules + 1)?;
        let package = if scope.starts_with('@') { format!("{scope}/{}", parts.get(modules + 2)?) } else { scope.to_string() };
        return Some(format!("npm:{}", package.to_ascii_lowercase()));
    }
    let name = parts.last()?;
    Some(format!("script:{}", name.split('.').next().unwrap_or(name).to_ascii_lowercase()))
}

/// argv of a process (KERN_PROCARGS2), when this process may read it.
#[cfg(target_os = "macos")]
pub(super) fn process_arguments(pid: i32) -> Option<Vec<String>> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    let mut size: libc::size_t = 0;
    // SAFETY: a size query with a null buffer, then a read into a buffer of that size.
    unsafe {
        if libc::sysctl(mib.as_mut_ptr(), 3, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) != 0 || size < 4 {
            return None;
        }
        let mut buffer = vec![0u8; size];
        if libc::sysctl(mib.as_mut_ptr(), 3, buffer.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) != 0 {
            return None;
        }
        buffer.truncate(size);
        let argc = i32::from_ne_bytes(buffer.get(..4)?.try_into().ok()?) as usize;
        let mut rest = &buffer[4..];
        let skip = rest.iter().position(|b| *b == 0)?; // the executable path
        rest = &rest[skip..];
        let start = rest.iter().position(|b| *b != 0)?; // its padding
        rest = &rest[start..];
        Some(rest.split(|b| *b == 0).take(argc).map(|a| String::from_utf8_lossy(a).into_owned()).collect())
    }
}

#[cfg(not(target_os = "macos"))]
pub(super) fn process_arguments(_pid: i32) -> Option<Vec<String>> {
    None
}

pub fn bundle_identifier(path: &str) -> Option<String> {
    let components: Vec<&str> = path.split('/').collect();
    let end = components.iter().position(|c| c.ends_with(".app")).or_else(|| components.iter().position(|c| c.ends_with(".xpc")))?;
    let bundle = components[..=end].join("/");
    let value = plist::Value::from_file(format!("{bundle}/Contents/Info.plist")).ok()?;
    value.as_dictionary()?.get("CFBundleIdentifier")?.as_string().map(str::to_ascii_lowercase)
}
