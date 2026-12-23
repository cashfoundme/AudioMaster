<script setup>
defineProps({ state: Object });
defineEmits(["reference"]);
const mix = [
  ["bass", "Bass weight", 5, "dB"],
  ["presence", "Vocal presence", 4, "dB"],
  ["space", "Vocal room", 25, "%"],
  ["target", "Integrated loudness", -5, "LUFS"],
];
const selectors = [
  ["target_loudness_mode", "Loudness mode", ["loudness", "youtube_loudness", "rms", "peak"]],
  ["ceiling_mode", "Ceiling mode", ["peak", "true_peak", "lowpass_true_peak"]],
  ["oversample", "Oversampling", [1, 2]],
  ["mastering_algorithm", "Algorithm", ["v1", "v2"]],
  ["preset", "Preset", ["general", "jazz", "classical", "pop"]],
  ["output_format", "Output format", ["wav", "mp3", "aac"]],
  ["bit_depth", "Bit depth", [16, 24, 32]],
  ["sample_rate", "Sample rate (Hz)", [0, 44100, 48000, 88200, 96000]],
];
const fields = [["target_loudness", "Target (dB)"], ["ceiling", "Ceiling (dB)"],
  ["low_cut_freq", "Low cut (Hz)"], ["high_cut_freq", "High cut (Hz)"]];
</script>

<template>
  <section v-if="state.selectedBackend === 'native'" class="engine">
    <h3>Native mix</h3>
    <div class="reference">
      <button class="btn btn-ghost btn-sm" @click="$emit('reference')">{{ state.referenceFile?.split('/').pop() || 'Choose reference' }}</button>
      <button class="btn btn-ghost btn-sm" v-if="state.referenceFile" @click="state.referenceFile = null">Remove</button>
    </div>
    <p>Hybrid Demucs separates bass and vocals locally. A reference adjusts bass, vocal presence and highs around your settings.</p>
    <label v-for="[key, label, max, unit] in mix" :key="key" class="slider">
      {{ label }} <output>{{ state.studio[key] }} {{ unit }}</output>
      <input type="range" :min="key === 'target' ? -24 : 0" :max="max"
        :step="key === 'space' ? 1 : 0.25" v-model.number="state.studio[key]" />
    </label>
    <label>WAV · 44.1 kHz
      <select v-model="state.studio.depth" class="form-input">
        <option v-for="depth in [16,24,32]" :value="depth" :key="depth">{{ depth }}-bit</option>
      </select>
    </label>
  </section>
  <section v-else class="engine">
    <h3>Bakuage Custom Mastering</h3>
    <p class="upload">Bakuage receives each source or 30-second preview and the selected reference. Previews use WAV.</p>
    <div class="reference">
      <button class="btn btn-ghost btn-sm" @click="$emit('reference')">{{ state.referenceFile?.split('/').pop() || 'Choose reference' }}</button>
      <button class="btn btn-ghost btn-sm" v-if="state.referenceFile" @click="state.referenceFile = null">Remove</button>
    </div>
    <div class="fields">
      <label v-for="[key,label,choices] in selectors" :key="key">{{ label }}
        <select class="form-input" v-model="state.bakuage[key]">
          <option v-for="option in choices" :key="option" :value="option">{{ option === 0 ? 'Source' : String(option).replaceAll('_',' ').toUpperCase() }}</option>
        </select>
      </label>
      <label v-for="[key,label] in fields" :key="key">{{ label }}
        <input class="form-input" type="number" step="any" v-model.number="state.bakuage[key]" />
      </label>
    </div>
    <label><input type="checkbox" v-model="state.bakuage.mastering" /> Automatic mastering</label>
    <label class="slider">Matching level <output>{{ Math.round(state.bakuage.mastering_matching_level * 100) }}%</output>
      <input type="range" min="0" max="1" step="0.01" :disabled="!state.bakuage.mastering" v-model.number="state.bakuage.mastering_matching_level" />
    </label>
    <label><input type="checkbox" v-model="state.bakuage.bass_preservation" /> Preserve bass</label>
    <label><input type="checkbox" v-model="state.bakuage.noise_reduction" /> Noise reduction</label>
  </section>
</template>

<style scoped>
.engine { display: grid; gap: 14px; font-size: 13px; margin-bottom: 18px; }
.engine p { color: var(--text-muted); line-height: 1.5; }
.engine .upload { color: #ffce8b; }
.fields { display: grid; grid-template-columns: repeat(2,minmax(0,1fr)); gap: 12px; }
.form-input { margin-top: 6px; }
.slider input { width: 100%; display: block; margin-top: 10px; }
input { accent-color: var(--cyan); }
output { float: right; color: var(--cyan); font-variant-numeric: tabular-nums; }
.reference { display: flex; flex-wrap: wrap; gap: 8px; overflow-wrap: anywhere; }
</style>
