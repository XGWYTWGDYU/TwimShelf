//! Why a link failed.
use serde::Serialize;

/// Why a link failed, kept with the job for the failure list: each app words every reason itself,
/// with what the person can do (for a private post: add the cookie of an account that can see it).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FailReason {
    /// The post is from a protected account, and no cookie set here can see it.
    Private,
    /// The post came back without media and no cookie is set: perhaps a protected account.
    MaybePrivate,
    /// The cookie route was chosen and no account cookie is set.
    NeedsCookie,
    /// X turned the account cookie down (expired or signed out).
    CookieRejected,
    /// The post was deleted, or does not exist.
    Gone,
    /// The post has no picture or video.
    NoMedia,
    RateLimited,
    Network,
    /// Not a post's link.
    BadLink,
    Other,
}

impl FailReason {
    pub fn code(self) -> &'static str {
        match self {
            Self::Private => "private", Self::MaybePrivate => "maybe_private", Self::NeedsCookie => "needs_cookie",
            Self::CookieRejected => "cookie_rejected", Self::Gone => "gone", Self::NoMedia => "no_media",
            Self::RateLimited => "rate_limited", Self::Network => "network", Self::BadLink => "bad_link", Self::Other => "other",
        }
    }
    pub fn from_code(c: &str) -> Option<Self> {
        [Self::Private, Self::MaybePrivate, Self::NeedsCookie, Self::CookieRejected, Self::Gone, Self::NoMedia,
         Self::RateLimited, Self::Network, Self::BadLink, Self::Other].into_iter().find(|r| r.code() == c)
    }

    /// The reason of a failed link: the first tagged error in the chain, else what the error is.
    pub fn of(e: &anyhow::Error) -> Self {
        for c in e.chain() {
            if let Some(f) = c.downcast_ref::<Failure>() { return f.0; }
            if let Some(p) = c.downcast_ref::<super::protected::ProtectedError>() { return Self::of_protected(p, false); }
            if let Some(r) = c.downcast_ref::<reqwest::Error>() {
                return match r.status() {
                    Some(s) if s.as_u16() == 429 => Self::RateLimited,
                    Some(_) => Self::Other,
                    None => Self::Network,
                };
            }
        }
        Self::Other
    }

    /// The reason of the protected-account route's error; `fx_private` when FxTwitter said the
    /// post is private (then "not found" means no account here can see it).
    pub fn of_protected(e: &super::protected::ProtectedError, fx_private: bool) -> Self {
        use super::protected::ProtectedError as P;
        match e {
            P::Unauthorized(_) => Self::CookieRejected,
            P::NotFound(_) => if fx_private { Self::Private } else { Self::Gone },
            P::RateLimited { .. } => Self::RateLimited,
            P::NoMedia => Self::NoMedia,
            P::Network(_) => Self::Network,
            P::Other(_) => if fx_private { Self::Private } else { Self::Other },
        }
    }
}

/// An error with its reason; it reads as its message.
#[derive(Debug)]
pub struct Failure(pub FailReason, pub String);
impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str(&self.1) }
}
impl std::error::Error for Failure {}

/// `bail!` with a reason.
pub fn fail(reason: FailReason, message: impl Into<String>) -> anyhow::Error { anyhow::Error::new(Failure(reason, message.into())) }
