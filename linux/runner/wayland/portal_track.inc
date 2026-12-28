// Runs inside FlutterScreenCapture::GetDisplayMedia. Register a WebRTC video
// track without opening X11 or starting a second desktop picker.
if (source_id == "hs-wayland") {
  auto source = base_->factory_->CreateCustomVideoSource(
      "portal", RTCMediaConstraints::Create());
  if (!source.get()) {
    result->Error("portal", "Cannot create a WebRTC video source.");
    return;
  }
  auto track = base_->factory_->CreateVideoTrack(source, uuid.c_str());
  if (!track.get()) {
    result->Error("portal", "Cannot create a WebRTC video track.");
    return;
  }
  const auto id = track->id().std_string();
  EncodableMap info;
  info[EncodableValue("id")] = EncodableValue(id);
  info[EncodableValue("label")] = EncodableValue(id);
  info[EncodableValue("kind")] = EncodableValue(track->kind().std_string());
  info[EncodableValue("enabled")] = EncodableValue(track->enabled());
  params[EncodableValue("videoTracks")] =
      EncodableValue(EncodableList{EncodableValue(info)});
  stream->AddTrack(track);
  base_->local_tracks_[id] = track;
  base_->video_sources_[id] = {source};
  base_->local_streams_[uuid] = stream;
  hs::attach(source);
  result->Success(EncodableValue(params));
  return;
}
