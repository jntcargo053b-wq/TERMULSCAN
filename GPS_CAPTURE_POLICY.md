# GPS Capture Policy

1. Do not hard-block capture by GPS accuracy.
2. A valid latitude/longitude is sufficient to capture.
3. Show the best available location when the camera opens and keep collecting updates. A reading up to 15 seconds old may be used as the last location.
4. Prefer a live reading within three seconds of the shutter. Among readings within 750 ms of the closest reading, prefer the smallest reported accuracy radius. If a fresh reading is unavailable, save the last eligible reading with its original accuracy and age.
5. If no eligible reading is available at the shutter, wait at most one second for the first fix. Photo saving can proceed without coordinates. Location updates stop when the camera closes or goes to the background.
6. Reverse-geocode using the coordinate selected for the photo.
7. Cache addresses for identical coordinates and the same building-number eligibility. Show a number only for a nearby address or building when the reported accuracy radius is 15 m or smaller.
8. Address retries use the stored capture coordinates.
