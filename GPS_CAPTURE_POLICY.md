# GPS Capture Policy

1. Do not hard-block capture by GPS accuracy.
2. A valid latitude/longitude is sufficient to capture.
3. Warm up location before opening the camera. Only measurements from the request after the camera returns can be saved for the photo.
4. After the camera returns, listen for fresh updates for up to four seconds when precise location is allowed.
5. Prefer the fix with the smallest reported accuracy radius during that window. A GPS fix reporting 10 m or better can end the wait early. If no fresh fix arrives, save the photo without coordinates. Approximate location permission still allows saving a photo.
6. Reverse-geocode using the coordinate selected for the photo.
7. Cache addresses for identical coordinates and the same building-number eligibility. Show a number only for a nearby address or building when the reported accuracy radius is 15 m or smaller.
8. Address retries use the stored capture coordinates.
