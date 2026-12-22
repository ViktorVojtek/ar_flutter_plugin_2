/// Why ARCore has stopped tracking the phone. Until it tracks again the phone
/// does not know where it is, so no model can be moved or turned. A name the
/// platform sends that this version does not know reads as [other].
enum ARTrackingPause {
  insufficientLight,
  insufficientFeatures,
  excessiveMotion,
  cameraUnavailable,
  other,
}
