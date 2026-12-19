//! The routing queries and notifications of `capabilities.js`, answered by the run's bridge.
use super::*;
use rquickjs::Ctx;
pub(super) fn install(ctx: &Ctx<'_>, bridge: Arc<dyn Bridge>) -> Result<()> {
    let b = bridge.clone();
    ctx.globals().set("__notify", Function::new(ctx.clone(), move |payload: String| -> String { b.notify(&payload) })?)?;
    ctx.globals().set("__cap", Function::new(ctx.clone(), move |operation: String, args: String| -> String { bridge.cap(&operation, &args) })?)?;
    ctx.eval::<(), _>(include_str!("capabilities.js"))?;
    Ok(())
}
