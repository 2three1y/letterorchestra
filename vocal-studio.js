// Vocal Studio: Web Audio engine. Plain JS, no libraries.
(function () {
  'use strict';

  var $ = function (id) { return document.getElementById(id); };
  var statusEl = $('vs-status');
  var errorEl = $('vs-error');
  var renderStatus = $('vs-render-status');

  var state = {
    ctx: null,
    beatBuf: null,
    take1Buf: null,
    take2Buf: null,
    playing: null,
    muffleVocal: false,
    muffleMix: false,
    panner: false,
    renderUrl: null
  };

  function say(msg) { statusEl.textContent = msg; }
  function fail(msg) { errorEl.textContent = msg; say(''); }
  function clearError() { errorEl.textContent = ''; }

  function ensureCtx() {
    if (!state.ctx) {
      var AC = window.AudioContext || window.webkitAudioContext;
      state.ctx = new AC();
    }
    if (state.ctx.state === 'suspended') state.ctx.resume();
    return state.ctx;
  }

  // Sound on: iOS needs a tap before any audio starts. Play a short chime.
  $('vs-sound-on').addEventListener('click', function () {
    var ctx = ensureCtx();
    var t = ctx.currentTime;
    [523.25, 659.25, 783.99].forEach(function (f, i) {
      var o = ctx.createOscillator();
      var g = ctx.createGain();
      o.frequency.value = f;
      g.gain.setValueAtTime(0.0001, t + i * 0.12);
      g.gain.exponentialRampToValueAtTime(0.2, t + i * 0.12 + 0.02);
      g.gain.exponentialRampToValueAtTime(0.0001, t + i * 0.12 + 0.25);
      o.connect(g).connect(ctx.destination);
      o.start(t + i * 0.12);
      o.stop(t + i * 0.12 + 0.3);
    });
    say('Audio is on.');
  });

  function decodeFile(file) {
    return file.arrayBuffer().then(function (buf) {
      return ensureCtx().decodeAudioData(buf);
    });
  }

  function updateLoaded() {
    var parts = [];
    parts.push('Beat: ' + (state.beatBuf ? 'loaded' : 'not loaded'));
    parts.push('Take 1: ' + (state.take1Buf ? 'loaded' : 'not loaded'));
    parts.push('Take 2: ' + (state.take2Buf ? 'loaded' : 'not loaded'));
    $('vs-loaded').textContent = parts.join('. ') + '.';
  }

  function loadInput(inputId, key, label) {
    $(inputId).addEventListener('change', function (e) {
      var file = e.target.files && e.target.files[0];
      if (!file) return;
      clearError();
      say('Loading ' + label + '.');
      decodeFile(file).then(function (b) {
        state[key] = b;
        say(label + ' loaded: ' + file.name + '.');
        updateLoaded();
      }).catch(function () {
        fail(label + ' could not be decoded. Try an MP3, WAV, or M4A file.');
      });
    });
  }
  loadInput('vs-beat-file', 'beatBuf', 'Beat');
  loadInput('vs-take1-file', 'take1Buf', 'Vocal take 1');
  loadInput('vs-take2-file', 'take2Buf', 'Vocal take 2');

  // Vocal buffers in play order, from the take choice.
  function vocalBuffers() {
    var choice = $('vs-takes').value;
    if (choice === '12') return [state.take1Buf, state.take2Buf].filter(Boolean);
    var one = choice === '2' ? state.take2Buf : state.take1Buf;
    return one ? [one] : [];
  }

  // Build the full graph into any context (live or offline) and start it.
  function buildGraph(ctx, dest, opts) {
    var offset = Math.max(0, parseFloat($('vs-offset').value) || 0);

    var master = ctx.createGain();
    master.gain.value = opts.masterGain;

    var beatGain = ctx.createGain();
    beatGain.gain.value = opts.beatGain;
    beatGain.connect(master);
    var beatSrc = ctx.createBufferSource();
    beatSrc.buffer = state.beatBuf;
    beatSrc.connect(beatGain);
    beatSrc.start(0);

    // Vocal takes play one after another, starting at the offset.
    var vocalGain = ctx.createGain();
    vocalGain.gain.value = opts.vocalGain;
    var vocalSources = [];
    var t = offset;
    vocalBuffers().forEach(function (buf) {
      var s = ctx.createBufferSource();
      s.buffer = buf;
      s.connect(vocalGain);
      s.start(t);
      vocalSources.push(s);
      t += buf.duration;
    });

    var vocalOut = vocalGain;
    if (opts.muffleVocal) {
      var lp1 = ctx.createBiquadFilter();
      lp1.type = 'lowpass';
      lp1.frequency.value = 800;
      vocalOut.connect(lp1);
      vocalOut = lp1;
    }
    var lfos = [];
    if (opts.panner) {
      var pan = ctx.createStereoPanner();
      var lfo = ctx.createOscillator();
      lfo.type = 'sine';
      lfo.frequency.value = opts.panRate;
      lfo.connect(pan.pan);
      lfo.start(0);
      lfos.push(lfo);
      vocalOut.connect(pan);
      vocalOut = pan;
    }
    vocalOut.connect(master);

    var out = master;
    if (opts.muffleMix) {
      var lp2 = ctx.createBiquadFilter();
      lp2.type = 'lowpass';
      lp2.frequency.value = 800;
      master.connect(lp2);
      out = lp2;
    }
    out.connect(dest);

    return { sources: [beatSrc].concat(vocalSources), lfos: lfos };
  }

  function currentOpts() {
    return {
      beatGain: parseFloat($('vs-beat-gain').value) / 100,
      vocalGain: parseFloat($('vs-vocal-gain').value) / 100,
      masterGain: parseFloat($('vs-master-gain').value) / 100,
      muffleVocal: state.muffleVocal,
      muffleMix: state.muffleMix,
      panner: state.panner,
      panRate: parseFloat($('vs-pan-rate').value)
    };
  }

  function updatePlayButton() {
    $('vs-play').setAttribute('aria-pressed', state.playing ? 'true' : 'false');
  }

  function stopPlayback(quiet) {
    if (!state.playing) return;
    var p = state.playing;
    state.playing = null;
    p.sources.forEach(function (s) { try { s.stop(); } catch (e) {} });
    p.lfos.forEach(function (l) { try { l.stop(); } catch (e) {} });
    updatePlayButton();
    if (!quiet) say('Playback stopped.');
  }

  function playMix() {
    if (!state.beatBuf) { fail('Load a beat before playing.'); return; }
    if (!vocalBuffers().length) { fail('Load at least one vocal take before playing.'); return; }
    clearError();
    stopPlayback(true);
    var ctx = ensureCtx();
    state.playing = buildGraph(ctx, ctx.destination, currentOpts());
    updatePlayButton();
    say('Playing mix.');
  }

  $('vs-play').addEventListener('click', playMix);
  $('vs-stop').addEventListener('click', function () { stopPlayback(false); });
  $('vs-restart').addEventListener('click', playMix);

  document.addEventListener('keydown', function (e) {
    if (e.key === 'Escape') { stopPlayback(false); return; }
    var tag = (e.target && e.target.tagName) || '';
    if (e.key === ' ' && !/INPUT|TEXTAREA|SELECT|BUTTON|AUDIO/.test(tag)) {
      e.preventDefault();
      if (state.playing) stopPlayback(false); else playMix();
    }
  });

  function toggle(btnId, key, label) {
    $(btnId).addEventListener('click', function () {
      state[key] = !state[key];
      var b = $(btnId);
      b.setAttribute('aria-pressed', state[key] ? 'true' : 'false');
      b.textContent = label + ': ' + (state[key] ? 'On' : 'Off');
      say(label + ' is ' + (state[key] ? 'on' : 'off') + '.');
      if (state.playing) playMix();
    });
  }
  toggle('vs-muffle-vocal', 'muffleVocal', '800 Hz muffle on vocal');
  toggle('vs-muffle-mix', 'muffleMix', '800 Hz muffle on whole mix');
  toggle('vs-panner', 'panner', '8D panner');

  [['vs-beat-gain', 'vs-beat-gain-out'], ['vs-vocal-gain', 'vs-vocal-gain-out'], ['vs-master-gain', 'vs-master-gain-out'], ['vs-pan-rate', 'vs-pan-rate-out']].forEach(function (p) {
    $(p[0]).addEventListener('input', function (e) { $(p[1]).textContent = e.target.value; });
  });

  // 16-bit PCM stereo WAV encoder.
  function encodeWav(buffer) {
    var ch = buffer.numberOfChannels, sr = buffer.sampleRate, len = buffer.length;
    var view = new DataView(new ArrayBuffer(44 + len * ch * 2));
    function str(off, s) { for (var i = 0; i < s.length; i++) view.setUint8(off + i, s.charCodeAt(i)); }
    str(0, 'RIFF'); view.setUint32(4, 36 + len * ch * 2, true); str(8, 'WAVE');
    str(12, 'fmt '); view.setUint32(16, 16, true); view.setUint16(20, 1, true);
    view.setUint16(22, ch, true); view.setUint32(24, sr, true);
    view.setUint32(28, sr * ch * 2, true); view.setUint16(32, ch * 2, true); view.setUint16(34, 16, true);
    str(36, 'data'); view.setUint32(40, len * ch * 2, true);
    var chans = [];
    for (var c = 0; c < ch; c++) chans.push(buffer.getChannelData(c));
    var off = 44;
    for (var i = 0; i < len; i++) {
      for (var c2 = 0; c2 < ch; c2++) {
        var s = Math.max(-1, Math.min(1, chans[c2][i]));
        view.setInt16(off, s < 0 ? s * 0x8000 : s * 0x7FFF, true);
        off += 2;
      }
    }
    return new Blob([view], { type: 'audio/wav' });
  }

  $('vs-render').addEventListener('click', function () {
    clearError();
    if (!state.beatBuf) { fail('Load a beat before rendering.'); return; }
    var vocals = vocalBuffers();
    if (!vocals.length) { fail('Load at least one vocal take before rendering.'); return; }
    var vocalLen = vocals.reduce(function (a, b) { return a + b.duration; }, 0);
    var offset = Math.max(0, parseFloat($('vs-offset').value) || 0);
    var total = Math.max(state.beatBuf.duration, offset + vocalLen);
    var sr = 44100;
    var Off = window.OfflineAudioContext || window.webkitOfflineAudioContext;
    var off = new Off(2, Math.ceil(total * sr), sr);
    renderStatus.textContent = 'Rendering mix. Please wait.';
    say('Rendering mix.');
    buildGraph(off, off.destination, currentOpts());
    off.startRendering().then(function (rendered) {
      var blob = encodeWav(rendered);
      if (state.renderUrl) URL.revokeObjectURL(state.renderUrl);
      state.renderUrl = URL.createObjectURL(blob);
      var a = $('vs-download');
      a.href = state.renderUrl;
      a.hidden = false;
      $('vs-rendered-audio').src = state.renderUrl;
      renderStatus.textContent = 'Render complete. Download is ready below.';
      say('Render complete. Download mix as WAV is ready.');
    }).catch(function () {
      renderStatus.textContent = '';
      fail('Render failed. Check that all files loaded and try again.');
    });
  });
})();
