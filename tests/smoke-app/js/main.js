"use strict";

function emitMarker(msg) {
  console.log(msg);
  if (typeof window.dump === "function") {
    window.dump(msg + "\n");
  }
}

document.addEventListener("DOMContentLoaded", () => {
  let count = 0;
  const stateEl = document.getElementById("smoke-state");
  const countEl = document.getElementById("smoke-count");
  const hintEl = document.getElementById("smoke-hint");
  const btn = document.getElementById("smoke-btn");

  function handleActivation() {
    count += 1;
    document.body.classList.remove("state-before");
    document.body.classList.add("state-after");
    stateEl.textContent = "SMOKE CLICKED";
    countEl.textContent = `COUNT: ${count}`;
    hintEl.textContent = "STATE VERIFIED";
    emitMarker(`SMOKE_MARKER:AFTER_CLICK count=${count}`);
  }

  btn.addEventListener("click", (ev) => {
    ev.stopPropagation();
    handleActivation();
  });

  document.body.addEventListener("click", () => {
    handleActivation();
  });

  emitMarker("SMOKE_MARKER:BEFORE_CLICK count=0");
});
