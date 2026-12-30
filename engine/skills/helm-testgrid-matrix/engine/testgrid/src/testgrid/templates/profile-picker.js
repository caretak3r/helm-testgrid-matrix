'use strict';
// Run profile picker. resolve() ports the jq program in
// engine/scripts/lib/profile-validate.sh; tests compare the two.
(function () {
  // cilium, istio and linkerd are listed under addons and cilium under cnis too.
  const allNames = (m) => [...new Set([...m.addons, ...m.cnis, ...m.istio_modes])];
  const only = (list, group) => list.filter((n) => group.includes(n));
  const minus = (list, drop) => list.filter((n) => !drop.includes(n));

  // Applies "+name", "-name" and bare "name" left to right (the --addons CSV).
  function applyOps(m, profile, csv) {
    if (!Object.hasOwn(m.presets, profile)) throw new Error('unknown profile: ' + profile);
    const known = allNames(m);
    const base = m.presets[profile];
    if (minus(base, known).length) throw new Error('invalid preset: ' + profile);
    let st = { enabled: [...base], defaults: [] };
    for (const op of csv === '' ? [] : csv.split(',')) {
      const name = op.replace(/^[+-]/, '');
      if (!known.includes(name)) throw new Error('unknown addon: ' + op);
      if (op === '-istio') {
        st = { enabled: minus(st.enabled, ['istio', ...m.istio_modes]), defaults: [] };
      } else if (op.startsWith('-')) {
        st = { enabled: minus(st.enabled, [name]), defaults: minus(st.defaults, [name]) };
      } else if (st.enabled.includes(name)) {
        // Already selected.
      } else if (name === 'istio' && !only(st.enabled, m.istio_modes).length) {
        st = { enabled: [...st.enabled, name], defaults: ['sidecar'] };
      } else if (m.istio_modes.includes(name)) {
        st = { enabled: [...st.enabled, name], defaults: [] };
      } else {
        st = { enabled: [...st.enabled, name], defaults: st.defaults };
      }
    }
    return st;
  }

  function finalize(m, profile, selected) {
    for (const pair of m.conflicts) {
      if (pair.every((n) => selected.includes(n))) {
        throw new Error('profile conflict: ' + pair.join(' + '));
      }
    }
    const cni = only(selected, m.cnis);
    const modes = only(selected, m.istio_modes);
    if (cni.length !== 1) throw new Error('select exactly one CNI');
    if (modes.length && !selected.includes('istio')) throw new Error(modes[0] + ' requires istio');
    if (selected.includes('istio') && !modes.length) {
      throw new Error('istio requires a mode: sidecar or ambient');
    }
    return {
      cluster_profile: profile,
      cni: cni[0],
      istio_mode: modes.length ? modes[0] : null,
      enabled_addons: only(selected, m.addons),
    };
  }

  // The same plan cts_validate_profile prints, or the same error message.
  function resolve(m, profile, csv) {
    try {
      const st = applyOps(m, profile, csv);
      const selected = [...st.enabled, ...st.defaults];
      return { ok: true, plan: finalize(m, profile, selected), selected };
    } catch (err) {
      return { ok: false, error: err.message };
    }
  }

  // The --addons CSV that turns the preset into the wanted set of names.
  function buildOps(m, profile, wanted) {
    if (!Object.hasOwn(m.presets, profile)) return [];
    const base = m.presets[profile];
    const want = new Set(wanted);
    const ops = [
      ...base.filter((n) => !want.has(n)).map((n) => '-' + n),
      ...allNames(m).filter((n) => want.has(n) && !base.includes(n)).map((n) => '+' + n),
    ];
    // "-istio" also clears the mode: put back a mode the user still wants.
    try {
      const st = applyOps(m, profile, ops.join(','));
      const have = [...st.enabled, ...st.defaults];
      for (const n of allNames(m)) if (want.has(n) && !have.includes(n)) ops.push('+' + n);
    } catch (err) {
      return ops;
    }
    return ops;
  }

  const SAFE_WORD = /^[A-Za-z0-9_@%+=:,./-]+$/;
  function shellQuote(s) {
    return SAFE_WORD.test(s) ? s : "'" + s.replace(/'/g, "'\\''") + "'";
  }

  // The exact dispatch-swarm.sh call. Flags are those of dispatch-swarm.sh --help.
  function buildCommand(profile, csv, projectDir, run) {
    const parts = ['bash', 'engine/scripts/dispatch-swarm.sh', projectDir, '--profile', profile];
    if (csv) parts.push('--addons', csv);
    if (run) parts.push('--run');
    return parts.map(shellQuote).join(' ');
  }

  // Names that conflict with the current selection, for the per-box notes.
  function conflictsWith(m, name, selected) {
    const partners = [];
    for (const pair of m.conflicts) {
      if (!pair.includes(name)) continue;
      for (const other of pair) if (other !== name && selected.includes(other)) partners.push(other);
    }
    return partners;
  }

  function init(doc) {
    const m = JSON.parse(doc.getElementById('profile-manifest').textContent);
    const radios = [...doc.querySelectorAll('input[name="preset"]')];
    const boxes = [...doc.querySelectorAll('input[name="addon"]')];
    const dirField = doc.getElementById('project-dir');
    const runFlag = doc.getElementById('run-flag');
    const status = doc.getElementById('profile-status');
    const command = doc.getElementById('profile-command');
    const copyBtn = doc.getElementById('copy-command');
    const copyStatus = doc.getElementById('copy-status');
    const planOut = {
      profile: doc.getElementById('plan-profile'),
      cni: doc.getElementById('plan-cni'),
      mode: doc.getElementById('plan-mode'),
      addons: doc.getElementById('plan-addons'),
    };

    const preset = () => radios.find((r) => r.checked).value;
    const checked = () => boxes.filter((b) => b.checked).map((b) => b.value);
    const setBoxes = (names) => boxes.forEach((b) => { b.checked = names.includes(b.value); });

    function update() {
      const profile = preset();
      const want = checked();
      const csv = buildOps(m, profile, want).join(',');
      const res = resolve(m, profile, csv);
      const shown = res.ok ? res.selected : want;
      if (res.ok) setBoxes(shown);
      for (const b of boxes) {
        const partners = conflictsWith(m, b.value, shown);
        const note = doc.getElementById(b.getAttribute('aria-describedby'));
        note.textContent = partners.length ? 'Conflicts with ' + partners.join(', ') : '';
        b.setAttribute('aria-invalid', String(!res.ok && b.checked && partners.length > 0));
      }
      status.textContent = res.ok ? '' : 'Cannot run this selection: ' + res.error;
      copyStatus.textContent = '';
      copyBtn.disabled = !res.ok;
      command.textContent = res.ok ? buildCommand(profile, csv, dirField.value, runFlag.checked) : '';
      planOut.profile.textContent = res.ok ? res.plan.cluster_profile : '';
      planOut.cni.textContent = res.ok ? res.plan.cni : '';
      planOut.mode.textContent = res.ok ? res.plan.istio_mode || 'none' : '';
      planOut.addons.textContent = res.ok ? res.plan.enabled_addons.join(', ') || 'none' : '';
    }

    for (const r of radios) {
      r.addEventListener('change', () => { setBoxes(m.presets[r.value]); update(); });
    }
    for (const el of [...boxes, dirField, runFlag]) el.addEventListener('change', update);
    dirField.addEventListener('input', update);
    copyBtn.addEventListener('click', () => {
      const text = command.textContent;
      const clip = doc.defaultView.navigator.clipboard;
      const done = (msg) => { copyStatus.textContent = msg; };
      if (!clip) return done('Copy is not available here. Select the command and copy it.');
      clip.writeText(text).then(
        () => done('Command copied.'),
        () => done('Copy failed. Select the command and copy it.'),
      );
    });
    doc.getElementById('profile-form').addEventListener('submit', (e) => e.preventDefault());
    setBoxes(m.presets[preset()]);
    update();
  }

  const api = { resolve, buildOps, buildCommand, shellQuote, conflictsWith, init };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else init(document);
})();
