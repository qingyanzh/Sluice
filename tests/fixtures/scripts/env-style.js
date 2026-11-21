// Original compatibility fixture: callback client detection and nested JSON work.
const environment = typeof $httpClient !== 'undefined' && typeof $loon === 'undefined';
setTimeout(() => {
  const body = JSON.parse($response.body);
  body.sluice = environment;
  $persistentStore.write(JSON.stringify(body), 'last');
  Promise.resolve().then(() => $done({body: $persistentStore.read('last')}));
}, 1);
