'use strict';
// Drives the real templates/profile-picker.js from pytest: JSON request on
// stdin, JSON answer on stdout.
const path = require('path');
const picker = require(path.join(__dirname, '..', 'src', 'testgrid', 'templates', 'profile-picker.js'));

class El {
  constructor(attrs = {}) {
    Object.assign(this, { checked: false, disabled: false, value: '', _text: '', attrs: {}, listeners: {} }, attrs);
  }
  get textContent() { return this._text; }
  set textContent(v) { this._text = String(v); }
  set innerHTML(_v) { throw new Error('innerHTML must not be used'); }
  getAttribute(k) { return this.attrs[k]; }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  addEventListener(type, fn) { (this.listeners[type] = this.listeners[type] || []).push(fn); }
  fire(type) { for (const fn of this.listeners[type] || []) fn({ preventDefault() {} }); }
}

function fakeDocument(m, clipboard) {
  const byId = {};
  const add = (id, el) => { byId[id] = el; return el; };
  add('profile-manifest', new El({ _text: JSON.stringify(m) }));
  for (const id of ['project-dir', 'run-flag', 'profile-status', 'profile-command', 'copy-command',
    'copy-status', 'plan-profile', 'plan-cni', 'plan-mode', 'plan-addons', 'profile-form']) add(id, new El());
  byId['project-dir'].value = 'examples/sample-product-chart';
  byId['run-flag'].checked = true;
  const radios = Object.keys(m.presets).map((name) => new El({ value: name }));
  const names = [...new Set([...m.addons, ...m.cnis, ...m.istio_modes])];
  const boxes = names.map((name, i) => {
    add('note-' + i, new El());
    return new El({ value: name, attrs: { 'aria-describedby': 'note-' + i } });
  });
  radios[0].checked = true;
  return {
    radios, boxes, byId,
    doc: {
      getElementById: (id) => byId[id],
      querySelectorAll: (sel) => (sel.includes('preset') ? radios : boxes),
      defaultView: { navigator: { clipboard } },
    },
  };
}

async function runDom(req) {
  const copied = [];
  const clipboard = { writeText: (t) => { copied.push(t); return Promise.resolve(); } };
  const { radios, boxes, byId, doc } = fakeDocument(req.manifest, clipboard);
  picker.init(doc);
  const snap = () => ({
    command: byId['profile-command'].textContent,
    status: byId['profile-status'].textContent,
    copyDisabled: byId['copy-command'].disabled,
    checked: boxes.filter((b) => b.checked).map((b) => b.value),
    notes: boxes.map((b) => byId[b.attrs['aria-describedby']].textContent).filter(Boolean),
    invalid: boxes.filter((b) => b.attrs['aria-invalid'] === 'true').map((b) => b.value),
    plan: ['profile', 'cni', 'mode', 'addons'].map((k) => byId['plan-' + k].textContent),
  });
  const out = [];
  for (const step of req.steps) {
    if (step.preset) {
      for (const r of radios) r.checked = r.value === step.preset;
      radios.find((r) => r.value === step.preset).fire('change');
    } else if (step.toggle) {
      const box = boxes.find((b) => b.value === step.toggle);
      box.checked = step.on;
      box.fire('change');
    } else if (step.dir !== undefined) {
      byId['project-dir'].value = step.dir;
      byId['project-dir'].fire('input');
    } else if (step.run !== undefined) {
      byId['run-flag'].checked = step.run;
      byId['run-flag'].fire('change');
    } else if (step.copy) {
      // A browser sends no click to a disabled button.
      if (!byId['copy-command'].disabled) byId['copy-command'].fire('click');
    }
    await new Promise((resolve) => setImmediate(resolve));
    out.push({ ...snap(), copyStatus: byId['copy-status'].textContent });
  }
  return { steps: out, copied };
}

let input = '';
process.stdin.on('data', (c) => { input += c; });
process.stdin.on('end', () => {
  const req = JSON.parse(input);
  let res = null;
  if (req.mode === 'resolve') {
    res = req.cases.map(([profile, csv]) => picker.resolve(req.manifest, profile, csv));
  } else if (req.mode === 'roundtrip') {
    // For each wanted set: the CSV from buildOps must resolve to that set.
    res = req.cases.map(([profile, wanted]) => {
      const csv = picker.buildOps(req.manifest, profile, wanted).join(',');
      return { csv, result: picker.resolve(req.manifest, profile, csv) };
    });
  } else if (req.mode === 'command') {
    res = req.cases.map((c) => picker.buildCommand(...c));
  } else if (req.mode === 'quote') {
    res = req.cases.map((s) => picker.shellQuote(s));
  } else if (req.mode === 'dom') {
    res = runDom(req);
  }
  Promise.resolve(res).then((out) => process.stdout.write(JSON.stringify(out)));
});
