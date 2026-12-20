<script setup>
defineProps({ loading: Boolean });
defineEmits(["more"]);
</script>

<template>
  <div class="mt-4 text-center">
    <button type="button" class="gn-btn-sec gn-btn-sm" :disabled="loading" @click="$emit('more')">
      {{ loading ? "Loading…" : "Load more" }}
    </button>
  </div>
</template>
