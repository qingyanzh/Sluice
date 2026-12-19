//! Outgoing email: verification codes and security notices, in Chinese or English.

use std::sync::Mutex;

use anyhow::{Context, Result};
use lettre::message::{header::ContentType, Mailbox};
use lettre::{AsyncSmtpTransport, AsyncTransport, Message, Tokio1Executor};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Lang {
    Zh,
    En,
}

impl Lang {
    /// Chinese when the request prefers it, English otherwise.
    pub fn from_accept_language(header: Option<&str>) -> Lang {
        let first = header.unwrap_or("").split(',').next().unwrap_or("").trim().to_ascii_lowercase();
        if first.starts_with("zh") {
            Lang::Zh
        } else {
            Lang::En
        }
    }
}

/// What to tell the address.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Notice {
    SignupCode {
        code: String,
    },
    RecoverCode {
        code: String,
    },
    KeyIssued,
    KeyRotated,
    KeyRecovered,
    NewDevice {
        name: String,
    },
    AccountDeleted,
    /// A paid license took effect; `until` is a date like 2027-11-05.
    LicensePaid {
        seats: i64,
        until: String,
    },
    /// An admin's answer to a report the user sent from the app.
    ReportReply {
        report: String,
        summary: String,
        message: String,
    },
}

impl Notice {
    pub fn render(&self, lang: Lang) -> (String, String) {
        let zh = lang == Lang::Zh;
        let footer = if zh {
            "\n\n如果这不是你本人的操作，请立即在 Sluice 网站找回账户密钥。\n— Sluice"
        } else {
            "\n\nIf this wasn't you, recover your account key on the Sluice website now.\n— Sluice"
        };
        match self {
            Notice::SignupCode { code } => {
                if zh {
                    (format!("Sluice 验证码：{code}"), format!("你的注册验证码是 {code}，10 分钟内有效。\n\n如果你没有注册 Sluice，请忽略这封邮件。\n— Sluice"))
                } else {
                    (
                        format!("Sluice code: {code}"),
                        format!("Your sign-up code is {code}. It is valid for 10 minutes.\n\nIf you didn't sign up for Sluice, ignore this email.\n— Sluice"),
                    )
                }
            }
            Notice::RecoverCode { code } => {
                if zh {
                    (
                        format!("Sluice 找回验证码：{code}"),
                        format!("你的找回验证码是 {code}，10 分钟内有效。验证后会签发新的账户密钥，旧密钥随即失效。{footer}"),
                    )
                } else {
                    (format!("Sluice recovery code: {code}"), format!("Your recovery code is {code}. It is valid for 10 minutes. Verifying it issues a new account key and the old one stops working.{footer}"))
                }
            }
            Notice::KeyIssued => {
                if zh {
                    ("欢迎使用 Sluice".into(), format!("你的 Sluice 账户已创建，账户密钥已签发。请妥善保存，我们无法再次显示它。{footer}"))
                } else {
                    (
                        "Welcome to Sluice".into(),
                        format!("Your Sluice account is ready and its key has been issued. Keep it safe; we cannot show it again.{footer}"),
                    )
                }
            }
            Notice::KeyRotated | Notice::KeyRecovered => {
                let how = match (self, zh) {
                    (Notice::KeyRotated, true) => "你在账户页签发了新的账户密钥",
                    (Notice::KeyRotated, false) => "You issued a new account key from the account page",
                    (_, true) => "你通过邮箱找回并签发了新的账户密钥",
                    (_, false) => "You recovered your account and a new key was issued",
                };
                if zh {
                    ("Sluice 账户密钥已更换".into(), format!("{how}。旧密钥已失效，各台 Mac 需要用新密钥重新登录。{footer}"))
                } else {
                    (
                        "Your Sluice account key changed".into(),
                        format!("{how}. The old key no longer works; sign in again on each Mac with the new one.{footer}"),
                    )
                }
            }
            Notice::LicensePaid { seats, until } if until == "lifetime" => {
                if zh {
                    ("Sluice 终身授权已生效".into(), format!("感谢购买！你的 Sluice 终身授权可用于 {seats} 台设备，永久有效。\n— Sluice"))
                } else {
                    (
                        "Your Sluice lifetime license is active".into(),
                        format!("Thank you! Your lifetime Sluice license covers {seats} Mac(s) and never expires.\n— Sluice"),
                    )
                }
            }
            Notice::LicensePaid { seats, until } => {
                if zh {
                    ("Sluice 授权已生效".into(), format!("感谢购买！你的 Sluice 授权可用于 {seats} 台设备，有效期至 {until}。\n— Sluice"))
                } else {
                    (
                        "Your Sluice license is active".into(),
                        format!("Thank you! Your Sluice license covers {seats} Mac(s) and is valid until {until}.\n— Sluice"),
                    )
                }
            }
            Notice::ReportReply { report, summary, message } => {
                if zh {
                    (
                        format!("关于你的反馈（{report}）"),
                        format!("你好，\n\n关于你在 Sluice 中提交的反馈「{summary}」：\n\n{message}\n\n如有补充，直接回复这封邮件即可。\n— Sluice"),
                    )
                } else {
                    (format!("About your report ({report})"), format!("Hello,\n\nAbout the report you sent from Sluice, “{summary}”:\n\n{message}\n\nReply to this email if there's anything to add.\n— Sluice"))
                }
            }
            Notice::AccountDeleted => {
                if zh {
                    (
                        "Sluice 账户已删除".into(),
                        "你的 Sluice 账户和相关数据已删除，账户密钥随之失效。\n\n如果这不是你本人的操作，请回复这封邮件联系我们。\n— Sluice".into(),
                    )
                } else {
                    ("Your Sluice account was deleted".into(), "Your Sluice account and its data have been deleted, and its key no longer works.\n\nIf this wasn't you, reply to this email.\n— Sluice".into())
                }
            }
            Notice::NewDevice { name } => {
                if zh {
                    ("新设备登录了你的 Sluice 账户".into(), format!("「{name}」刚刚用你的账户密钥登录。{footer}"))
                } else {
                    ("A new device signed in to Sluice".into(), format!("\"{name}\" just signed in with your account key.{footer}"))
                }
            }
        }
    }
}

/// Where mail goes.
// One Mailer lives for the whole service, so the SMTP variant's size doesn't matter.
#[allow(clippy::large_enum_variant)]
pub enum Mailer {
    /// Real delivery over SMTP (`smtps://user:pass@host:465` or `smtp://…:587` with STARTTLS).
    Smtp { transport: AsyncSmtpTransport<Tokio1Executor>, from: Mailbox },
    /// Development: write mail to the log.
    Log,
    /// Tests: keep mail in memory.
    Memory(Mutex<Vec<(String, Notice)>>),
}

impl Mailer {
    pub fn from_env() -> Result<Mailer> {
        let url = crate::env("SMTP_URL", "");
        if url.is_empty() {
            tracing::warn!("SMTP_URL is not set: mail is written to the log only");
            return Ok(Mailer::Log);
        }
        let from: Mailbox = crate::env("MAIL_FROM", "Sluice <no-reply@sluice.top>").parse().context("MAIL_FROM")?;
        let transport = AsyncSmtpTransport::<Tokio1Executor>::from_url(&url).context("SMTP_URL")?.build();
        Ok(Mailer::Smtp { transport, from })
    }

    pub async fn send(&self, to: &str, notice: Notice, lang: Lang) -> Result<()> {
        match self {
            Mailer::Smtp { transport, from } => {
                let (subject, body) = notice.render(lang);
                let message =
                    Message::builder().from(from.clone()).to(to.parse().context("recipient")?).subject(subject).header(ContentType::TEXT_PLAIN).body(body)?;
                transport.send(message).await.context("smtp send")?;
            }
            Mailer::Log => {
                let (subject, body) = notice.render(lang);
                tracing::info!(to, subject, body, "mail (log only)");
            }
            Mailer::Memory(sent) => sent.lock().unwrap_or_else(|e| e.into_inner()).push((to.to_string(), notice)),
        }
        Ok(())
    }

    /// Tests: the last code mailed to `to`.
    pub fn last_code(&self, to: &str) -> Option<String> {
        let Mailer::Memory(sent) = self else { return None };
        sent.lock().unwrap_or_else(|e| e.into_inner()).iter().rev().find_map(|(addr, n)| match n {
            Notice::SignupCode { code } | Notice::RecoverCode { code } if addr == to => Some(code.clone()),
            _ => None,
        })
    }

    pub fn sent(&self) -> Vec<(String, Notice)> {
        match self {
            Mailer::Memory(sent) => sent.lock().unwrap_or_else(|e| e.into_inner()).clone(),
            _ => Vec::new(),
        }
    }
}
