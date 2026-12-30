# dynamic_modules

What `patchlane_client` calls in the engine. An app does not name it.

In an app built with plain Flutter every function here does nothing. When Patchlane builds the app, it compiles a library with the same functions in this one's place, which calls the engine. The name has to stay as it is: the compiler goes by it.
