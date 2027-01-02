// Satisfy Emscripten's link checks while keeping fiber switches observable.
addToLibrary({
  start_unwind: function () { throw Error("Unexpected Asyncify unwind"); },
  stop_rewind: function () { throw Error("Unexpected Asyncify rewind"); },
});
