# 类型来源对照表 (type map)

由 CarMode 5.0 二进制的 Swift 符号表（205 个顶层类型）与 CarWithin v1.1.2 仓库（`App/` + `Sources/`）逐名比对生成。

- 与 CarWithin v1.1.2 源码**同名**：136 个
- CarMode 自有（CarWithin 中找不到同名定义）：69 个

> 同名为强证据（`PxcConnection`、`ZeehoOutput`、`Kove450RRRecovery`、`NS150LAIdentity` 这类命名不可能是巧合）；同名不等于逐字相同，CarMode 对其中一部分做过裁剪与分叉（见 README）。


## 一、CarWithin 来源的 136 个类型

| CarMode 顶层类型 | CarWithin v1.1.2 文件 |
| --- | --- |
| `AccessoryIdentity` | `Sources/TDSCarKitCore/AccessoryIdentity.swift` |
| `AccessoryMessages` | `Sources/TDSCarKitCore/AccessoryMessages.swift` |
| `AirPlayCredentials` | `App/AirPlayCredentials.swift` |
| `AnnexB` | `Sources/TDSCarKitCore/AnnexB.swift` |
| `AppDelegate` | `App/AppDelegate.swift` |
| `AudioDatagramPort` | `App/CarPlayAudio.swift` |
| `AudioStream` | `Sources/TDSCarKitCore/AudioStream.swift` |
| `BLEFrame` | `Sources/TDSCarKitCore/BLEFrame.swift` |
| `BLEFrameParser` | `Sources/TDSCarKitCore/BLEFrame.swift` |
| `BigInt` | `Sources/TDSCarKitCore/Vendor/BigInt/BigInt.swift` |
| `BigUInt` | `Sources/TDSCarKitCore/Vendor/BigInt/BigUInt.swift` |
| `BitReader` | `Sources/TDSCarKitCore/VideoCodec.swift` |
| `CarLifeOutput` | `App/CarLifeOutput.swift` |
| `CarPlayAudio` | `App/CarPlayAudio.swift` |
| `CarPlayMediaSession` | `App/CarPlayMediaSession.swift` |
| `CfmotoOutput` | `App/CfmotoOutput.swift` |
| `CfmotoProfile` | `App/CfmotoOutput.swift` |
| `ConfigurationError` | `App/ReceiverConfiguration.swift` |
| `ControlCipher` | `Sources/TDSCarKitCore/Pairing.swift` |
| `EasyConnDiscovery` | `App/EasyConnDiscovery.swift` |
| `EasyConnInstrumentQR` | `App/EasyConnDiscovery.swift` |
| `EasyConnLegacyBridge` | `App/EasyConnLegacyBridge.swift` |
| `EryaConnection` | `App/EryaConnection.swift` |
| `EryaProtocol` | `App/EryaProtocol.swift` |
| `EylinkOutput` | `App/EylinkOutput.swift` |
| `EylinkPacket` | `App/EylinkOutput.swift` |
| `EylinkProfile` | `App/EylinkOutput.swift` |
| `H264AnnexB` | `App/NinebotProtocol.swift` |
| `H264CallbackBox` | `App/NinebotH264Encoder.swift` |
| `H264EncodedFrame` | `App/NinebotH264Encoder.swift` |
| `H264Encoder` | `App/NinebotH264Encoder.swift` |
| `H264EncoderError` | `App/NinebotH264Encoder.swift` |
| `H264Surface` | `App/H264Surface.swift` |
| `HEVCProfile` | `Sources/TDSCarKitCore/VideoCodec.swift` |
| `HuidSignerError` | `App/EasyConnHuidSigner.swift` |
| `IAP2Event` | `Sources/TDSCarKitCore/IAP2.swift` |
| `IAP2Message` | `Sources/TDSCarKitCore/IAP2.swift` |
| `IAP2Packet` | `Sources/TDSCarKitCore/IAP2.swift` |
| `IAP2Parameter` | `Sources/TDSCarKitCore/IAP2.swift` |
| `IAP2Parser` | `Sources/TDSCarKitCore/IAP2.swift` |
| `InstrumentFrameSize` | `App/TailingDisplayProfile.swift` |
| `InstrumentVideoCanvas` | `App/InstrumentVideoCanvas.swift` |
| `Kove450RRConnection` | `App/Kove450RRConnection.swift` |
| `Kove450RRProtocol` | `App/Kove450RRProtocol.swift` |
| `Kove450RRRecovery` | `App/Kove450RRRecovery.swift` |
| `Kove800XEYOutput` | `App/Kove800XEYOutput.swift` |
| `Kove800XProfile` | `App/Kove24Protocol.swift` |
| `KoveConnection` | `App/Kove24Connection.swift` |
| `KoveControlEvent` | `App/Kove24Protocol.swift` |
| `KoveControlParser` | `App/Kove24Protocol.swift` |
| `KoveFrameLayout` | `App/Kove24Protocol.swift` |
| `KoveOutput` | `App/Kove24Output.swift` |
| `KoveProtocol` | `App/Kove24Protocol.swift` |
| `KoveVideoSourceLease` | `App/KoveVideoSourceLease.swift` |
| `Link` | `App/ANTBMSClient.swift`, `App/CarLifeOutput.swift` |
| `MFiSAP` | `Sources/TDSCarKitCore/MFiSAP.swift` |
| `MediaTCPConnection` | `App/MediaSockets.swift` |
| `MediaTCPListener` | `App/MediaSockets.swift` |
| `MediaTiming` | `App/MediaSockets.swift` |
| `MicrophonePacketizer` | `Sources/TDSCarKitCore/AudioStream.swift` |
| `MotorcycleOutput` | `App/MotorcycleOutput.swift` |
| `MotorcycleProfile` | `App/MotorcycleProfile.swift` |
| `NS150LAIdentity` | `App/TailingNS150LAIdentity.swift` |
| `NativeAudioDecoder` | `App/CarPlayAudio.swift` |
| `NativeMicrophone` | `App/CarPlayAudio.swift` |
| `NativeOpusEncoder` | `App/CarPlayAudio.swift` |
| `NativeReceiver` | `App/NativeReceiver.swift` |
| `NinebotProtocolError` | `App/NinebotProtocol.swift` |
| `OPACK` | `Sources/TDSCarKitCore/OPACK.swift` |
| `OPACKValue` | `Sources/TDSCarKitCore/OPACK.swift` |
| `PCMFormat` | `Sources/TDSCarKitCore/AudioStream.swift` |
| `PairSetup` | `Sources/TDSCarKitCore/PairSetup.swift` |
| `PairVerify` | `Sources/TDSCarKitCore/Pairing.swift` |
| `ProtocolError` | `Sources/TDSCarKitCore/Binary.swift` |
| `PxcConnection` | `App/PxcConnection.swift` |
| `RTSPParser` | `Sources/TDSCarKitCore/RTSP.swift` |
| `RTSPRequest` | `Sources/TDSCarKitCore/RTSP.swift` |
| `RTSPResponse` | `Sources/TDSCarKitCore/RTSP.swift` |
| `ReceiverAudioFormat` | `Sources/TDSCarKitCore/AudioStream.swift` |
| `ReceiverConfiguration` | `App/ReceiverConfiguration.swift` |
| `ReleaseVersion` | `App/AppReleaseService.swift` |
| `SRPServer` | `Sources/TDSCarKitCore/PairSetup.swift` |
| `SameDeviceProbe` | `App/SameDeviceProbe.swift` |
| `SceneDelegate` | `App/AppDelegate.swift` |
| `ScreenStream` | `Sources/TDSCarKitCore/ScreenStream.swift` |
| `SecKeyHuidEncoding` | `App/EasyConnHuidSigner.swift` |
| `SecKeyHuidSigner` | `App/EasyConnHuidSigner.swift` |
| `ShouquConnection` | `App/ShouquConnection.swift` |
| `ShouquPorts` | `App/ShouquProtocol.swift` |
| `ShouquProtocol` | `App/ShouquProtocol.swift` |
| `TLV8` | `Sources/TDSCarKitCore/Pairing.swift` |
| `TailingAVCConfigurationRecord` | `App/TailingH264Decoder.swift` |
| `TailingConnection` | `App/TailingConnection.swift`, `App/Zeeho62Legacy.swift` |
| `TailingDiscovery` | `App/TailingDiscovery.swift` |
| `TailingDisplayProfile` | `App/TailingDisplayProfile.swift`, `App/Zeeho62Legacy.swift` |
| `TailingError` | `App/TailingProtocol.swift`, `App/Zeeho62Legacy.swift` |
| `TailingH264Decoder` | `App/TailingH264Decoder.swift` |
| `TailingH264DecoderCallbackBox` | `App/TailingH264Decoder.swift` |
| `TailingH264DecoderError` | `App/TailingH264Decoder.swift` |
| `TailingIdentity` | `App/TailingIdentity.swift` |
| `TailingPhoneInfo` | `App/TailingConnection.swift`, `App/Zeeho62Legacy.swift` |
| `TailingPorts` | `App/TailingConnection.swift`, `App/Zeeho62Legacy.swift` |
| `TailingProtocol` | `App/TailingProtocol.swift`, `App/Zeeho62Legacy.swift` |
| `TailingSocket` | `App/TailingSocket.swift` |
| `ThinkerRideBLE` | `App/ThinkerRideBLE.swift` |
| `ThinkerRideConnection` | `App/ThinkerRideConnection.swift` |
| `ThinkerRideProtocol` | `App/ThinkerRideProtocol.swift` |
| `Units` | `Sources/TDSCarKitCore/Vendor/BigInt/Codable.swift` |
| `VideoCodec` | `Sources/TDSCarKitCore/VideoCodec.swift` |
| `VideoParameterSets` | `Sources/TDSCarKitCore/VideoCodec.swift` |
| `WiFiCredentials` | `App/AirPlayCredentials.swift` |
| `YunmoConnection` | `App/YunmoConnection.swift` |
| `YunmoProtocol` | `App/YunmoProtocol.swift` |
| `Zeeho62MediaSize` | `App/Zeeho62MediaSize.swift` |
| `ZeehoBitrate` | `App/TailingDisplayProfile.swift` |
| `ZeehoButtonCode` | `App/ZeehoInput.swift` |
| `ZeehoButtonMapping` | `App/ZeehoInput.swift` |
| `ZeehoCanvas` | `App/TailingDisplayProfile.swift` |
| `ZeehoEncodeProfile` | `App/TailingDisplayProfile.swift` |
| `ZeehoFrameRate` | `App/TailingDisplayProfile.swift` |
| `ZeehoInputEvent` | `App/ZeehoInput.swift` |
| `ZeehoInputParsing` | `App/ZeehoInput.swift` |
| `ZeehoKeyEventType` | `App/ZeehoInput.swift` |
| `ZeehoOutput` | `App/Zeeho62Legacy.swift`, `App/ZeehoOutput.swift` |
| `ZeehoRelayBuffer` | `App/TailingDisplayProfile.swift` |
| `ZxMotoAVCConfigurationRecord` | `App/ZxMotoH264Decoder.swift` |
| `ZxMotoConnection` | `App/ZxMotoOutput.swift` |
| `ZxMotoError` | `App/ZxMotoOutput.swift` |
| `ZxMotoH264Decoder` | `App/ZxMotoH264Decoder.swift` |
| `ZxMotoH264DecoderCallbackBox` | `App/ZxMotoH264Decoder.swift` |
| `ZxMotoH264DecoderError` | `App/ZxMotoH264Decoder.swift` |
| `ZxMotoMetrics` | `App/ZxMotoOutput.swift` |
| `ZxMotoOutput` | `App/ZxMotoOutput.swift` |
| `ZxMotoProfile` | `App/ZxMotoOutput.swift` |
| `ZxMotoSocket` | `App/ZxMotoSocket.swift` |
| `ZxMotoSocketError` | `App/ZxMotoSocketError.swift` |

## 二、CarMode 自有（69 个）

`AppTheme`、`BikeConfiguration`、`BikeEasyConnDiscovery`、`BikeEngine`、`BikeNetworkView`、`BikePickerView`、`BikePickere11V`、`BikeProfile`、`Brand`、`BrowserBackgroundAudio`、`BrowserJPEGEncoder`、`BrowserProjection`、`CarLifeExternalAccessory`、`CarLifeMusicConverter`、`CarLifeSession`、`CarLinkBluetooth`、`CarLinkMusic`、`CarLinkOutput`、`CarModeDiagnostics`、`CarModeSession`、`CarModeUpdates`、`ColorResource`、`DiagnosticArchive`、`DiagnosticEvent`、`DisplayFit`、`DisplayOrientation`、`DisplayResolution`、`EasyConnOutput`、`EasyConnTranscoder`、`EasyConnWire`、`H264AccessUnit`、`H264DeliveryBuffer`、`H264Sample`、`ImageResource`、`InstrumentQRScanner`、`LicenseView`、`LivePictureIn`、`LivePictureInPicture`、`Log`、`LogFileExporter`、`LogRedactor`、`LogView`、`MotorcycleOutputAdapter`、`MotorcycleVideo`、`NetworkSettingsView`、`Panel`、`PreviewTouchGesture`、`ProjectionOutput`、`ProjectionRoute`、`ProjectionTouchRouter`、`QRPage`、`ReleaseList`、`ResourceBundleClass`、`SessionGate`、`ShareSheet`、`Surface`、`SurfaceHost`、`SurfaceView`、`TextPage`、`UpdateSection`、`VideoSize`、`WiFiPasswordStore`、`ZeehoVideo`、`h264CompressionCallback`、`normalizedPreviewPoint`、`primes`、`pseudoPrimes`、`tailingDecompressionCallback`、`zxMotoDecompressionCallback`