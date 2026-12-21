<script setup>
import { ref, onMounted } from "vue";
import { invoke } from "@tauri-apps/api/core";


const emit = defineEmits(["close"]);
const code = ref("");
const error = ref("");
const busy = ref(false);
const folders = ref({ original: "", mastered: "" });

async function choose(key) {
  const { open } = await import("@tauri-apps/plugin-dialog");
  const path = await open({ directory: true, multiple: false });
  if (path) folders.value[key] = path;
}

async function bridge(action) {
  busy.value = true;
  error.value = "";
  try {
    code.value = await invoke("remote_bridge", {
      action, folders: action === "start" && folders.value.original ? folders.value : null,
    });
  } catch (e) {
    error.value = String(e);
  } finally {
    busy.value = false;
  }
}
onMounted(() => bridge("status"));
</script>
<template>
  <div class="dialog-overlay" @click.self="emit('close')">
    <section class="dialog remote" role="dialog" aria-label="AudioMaster Remote">
      <h2>iPhone Remote</h2>
      <p>Start on a trusted network. Audio and pairing use local HTTP on port 8765. Leave AudioMaster open while connected.</p>
      <template v-if="!code">
        <h3>Library folders</h3>
        <p>Choose both folders to update your Library, or leave both blank to use your saved setup.</p>
        <button v-for="(path,key) in folders" :key="key" class="btn btn-ghost" @click="choose(key)">{{ key === 'original' ? 'Originals' : 'Masters' }} · {{ path || 'Choose folder' }}</button>
        <button class="btn btn-primary" :disabled="busy || !!folders.original !== !!folders.mastered" @click="bridge('start')">Start Remote</button>
      </template>
      <template v-else>
        <strong>{{ code }}</strong>
        <p>On iPhone, open Mac and select this computer. A new pairing code works once for five minutes. Restart Remote to generate another.</p>
        <button class="btn btn-ghost" :disabled="busy" @click="bridge('stop')">Stop Remote and clear temporary jobs</button>
      </template>
      <p role="alert" v-if="error">{{ error }}</p>
      <button class="btn btn-ghost" @click="emit('close')">Close</button>
    </section>
  </div>
</template>
<style scoped>
.remote { display: grid; gap: 14px; }
.remote p { line-height: 1.6; font-size: 13px; color: var(--text-muted); }
.remote strong { font-size: 36px; letter-spacing: 6px; color: var(--cyan); }
.remote button { white-space: normal; overflow-wrap: anywhere; }
</style>
