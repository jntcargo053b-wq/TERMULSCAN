# GPS Capture Policy

1. Do not hard-block capture by GPS accuracy.
2. A valid latitude/longitude is sufficient to capture.
3. Start collecting location updates when the in-app camera opens. Use only measurements from the active camera session.
4. At the shutter, look for a fix from the preceding three seconds. Among fixes within 750 ms of the closest reading, prefer the smallest reported accuracy radius.
5. When a precise fix is still unavailable, collect for up to two more seconds. Save without coordinates if no fix arrives. Location updates stop when the camera closes or goes to the background.
6. Reverse-geocode using the coordinate selected for the photo.
7. Cache addresses for identical coordinates and the same building-number eligibility. Show a number only for a nearby address or building when the reported accuracy radius is 15 m or smaller.
8. Address retries use the stored capture coordinates.
