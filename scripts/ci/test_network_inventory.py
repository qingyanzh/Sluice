import json
from pathlib import Path
import tempfile
import unittest
import network_inventory as ni

class InventoryTests(unittest.TestCase):
 def test_runtime_spawns_dispatch_callbacks_and_direct_http_are_registered(self):
  samples = {
   'handle.spawn(async move { publish(); });': 'async',
   'DispatchQueue.main.asyncAfter(deadline: .now() + 1) { publish() }': 'callback',
   'view.task(id: version) { await refresh() }': 'async',
   '.task { await refresh() }': 'async',
   'outbox.async { publish() }': 'callback',
   'session.data(for: request)': 'network-request',
   'URLSession.sluiceServers.data(for: request)': 'network-request',
  }
  for source, kind in samples.items():
   self.assertIn(kind, [row[0] for row in ni.sites(source)], source)
 def test_configd_writes_are_system_writes_not_reads(self):
  for call in ('SCDynamicStoreAddTemporaryValue(store, key, dict);', 'SCDynamicStoreRemoveValue(store, key);',
               'SCDynamicStoreSetValue(store, key, dict);', 'SCDynamicStoreAddValue(store, key, dict);'):
   self.assertEqual([row[0] for row in ni.sites(call)], ['system-write'], call)
  self.assertEqual([row[0] for row in ni.sites('SCDynamicStoreCopyValue(store, key);')], ['network-read'])
 def test_server_background_work_is_in_scope(self):
  with tempfile.TemporaryDirectory() as d:
   root=Path(d);(root/'server/src').mkdir(parents=True)
   (root/'server/src/account.rs').write_text('fn spawn_sweeper() { tokio::spawn(async { sweep(); }); }')
   self.assertIn('server/src/account.rs', ni.capture(root)['files'])
 def test_new_or_changed_sites_are_not_silently_accepted(self):
  a={'files':{'src/a.rs':ni.sites('fn active() { tokio::spawn(async {}); }')}}
  b={'files':{'src/a.rs':ni.sites('fn active() { tokio::spawn(async { run(); }); }')}}
  self.assertTrue(ni.check(a,b))
  self.assertFalse(ni.check(a,a))
 def test_comments_and_test_modules_are_not_registered(self):
  source='// tokio::spawn(ignored);\nfn start() {\n self.maintenance.spawn(async {});\n}\n#[cfg(test)]\nmod tests { tokio::spawn(test); }'
  found=ni.sites(source)
  self.assertEqual(len(found),1)
  self.assertEqual(found[0][1],'start')
 def test_missing_owners_and_removed_sites_produce_diffs(self):
  self.assertTrue(ni.check({'files':{'a':[]}}, {'files':{}}))
  with tempfile.TemporaryDirectory() as d:
   root=Path(d);(root/'src/router').mkdir(parents=True)
   (root/'src/router/tests.rs').write_text('tokio::spawn(test);')
   (root/'src/router/health.rs').write_text('fn check() {\nself.maintenance.spawn(async {});\n}')
   rows=ni.capture(root)['files']
   self.assertEqual(list(rows),['src/router/health.rs'])
   self.assertEqual(rows['src/router/health.rs']['owner'],'Router.Maintenance')

if __name__=='__main__':unittest.main()

class LexicalReviewGateTests(unittest.TestCase):
 def test_multiline_async_body_and_literals_are_reviewed(self):
  before='''fn start() {
    tokio::spawn(async move {
        fetch("https://one.invalid").await;
    });
}'''
  after=before.replace('one.invalid','two.invalid')
  self.assertTrue(ni.check(ni.sites(before),ni.sites(after)))
  swift='''func start() {
    Task(priority: .utility) {
        await fetch("one")
    }
}'''
  self.assertTrue(ni.check(ni.sites(swift),ni.sites(swift.replace('fetch','erase'))))
  self.assertEqual(len(ni.sites(swift)),1)

 def test_production_after_test_module_is_not_exempt(self):
  source='''#[cfg(test)]
mod tests {
    fn fixture() { tokio::spawn(async {}); }
}
fn production() {
    tokio::spawn(async { work(); });
}
'''
  found=ni.sites(source)
  self.assertEqual(len(found),1)
  self.assertEqual(found[0][1],'production')

 def test_nested_comments_and_raw_strings_are_not_executable_sites(self):
  source='''/* outer /* nested */ tokio::spawn(fake) */
fn production<'a>() {
    let a = r###"Task { fake(); }"###;
    let b = "tokio::spawn(ignored)";
    let c = '}';
    tokio::spawn(async { real(); }); // Task { ignored() }
}'''
  found=ni.sites(source)
  self.assertEqual(len(found),1)
  self.assertEqual(found[0][1],'production')

 def test_multiple_calls_on_one_line_and_callback_bodies_are_reviewed(self):
  self.assertEqual(len(ni.sites('fn f() { Task { one() }; Task { two() }; }')),2)
  before='''func f() {
    monitor.pathUpdateHandler = { path in
       apply(path)
    }
}'''
  after=before.replace('apply(path)','drop(path)')
  self.assertTrue(ni.check(ni.sites(before),ni.sites(after)))
  self.assertEqual(ni.sites(before)[0][0],'callback')

 def test_declarations_do_not_count_as_calls(self):
  self.assertEqual(ni.sites('fn spawn_monitor() {}\nfunc hasPrimaryService() -> Bool { true }'),[])
  self.assertEqual(len(ni.sites('fn spawn_monitor() { tokio::spawn(async {}); }')),1)

 def test_scanner_is_a_gate_not_a_general_owner_fallback_for_new_files(self):
  with tempfile.TemporaryDirectory() as d:
   root=Path(d);(root/'src').mkdir()
   (root/'src/new_worker.rs').write_text('fn run() { Task { network() }; }')
   row=ni.capture(root)['files']['src/new_worker.rs']
   self.assertIn('sites',row)
   self.assertTrue(ni.check({'files':{}},ni.capture(root)))
