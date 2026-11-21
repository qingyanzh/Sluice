// Original cron/event fixture; the kernel buffers notifications without an app.
$notification.post('任务完成', '', $argument, {'auto-dismiss': true});
$done();
