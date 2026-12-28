document.documentElement.classList.add("loading");

document.addEventListener("DOMContentLoaded", async () => {
  const video = document.querySelector(".pass video");
  const motion = matchMedia("(min-width: 900px) and (min-aspect-ratio: 1/1) and (hover: hover) and (prefers-reduced-motion: no-preference)");

  function showPrint() {
    video.pause();
    video.hidden = true;
  }

  function playback() {
    if (!motion.matches) return showPrint();
    if (document.hidden) return video.pause();
    if (!video.src) video.src = "Pass.mp4";
    return video.play().then(() => { video.hidden = video.paused; }, showPrint);
  }

  video.addEventListener("error", showPrint);
  document.addEventListener("visibilitychange", playback);
  motion.addEventListener("change", playback);

  const videoTimeout = setTimeout(() => {
    if (video.hidden) showPrint();
  }, 5000);
  await Promise.allSettled([
    ...Array.from(document.images, image => image.decode()),
    document.fonts.ready,
    playback(),
  ]);
  clearTimeout(videoTimeout);
  document.documentElement.classList.replace("loading", "ready");
});
