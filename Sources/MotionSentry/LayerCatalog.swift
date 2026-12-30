import Foundation

/// Every layer the app knows about, in one list, registered once at launch.
///
/// Order within a group is the order the panel shows, so the cheap and generally
/// useful ones come first and the expensive or situational ones come last.
enum LayerCatalog {

    static func buildAndRegister() {
        var layers: [AILayer] = []

        // Vision — reading the main detector first, since these cost nothing.
        layers += [
            ObjectLabelLayer(),
            TrackingLayer(),
            FaceLayer(),
            BodyPoseLayer(),
            HandPoseLayer(),
            HandLandmarkerLayer(),
            FaceLandmarkLayer(),
            AnimalLayer(),
            SceneClassifyLayer(),
            ColourAttributeLayer(),
            VehicleLayer(),
            WindowWatchLayer(),
            SceneTextLayer(),
            PlateLayer(),
            BarcodeLayer(),
            OrientedBoxLayer(),
            HorizonLayer(),
            PersonSegmentationLayer(),
            InstanceMaskLayer(),
            SaliencyLayer(attention: true),
            SaliencyLayer(attention: false),
            OpticalFlowLayer(),
            TrajectoryLayer(),
            ReIdentificationLayer(),
            SceneAnomalyLayer(),
            // Downloaded Core ML models rather than Apple framework requests.
            MonocularDepthLayer(),
            SemanticSegmentationLayer(),
            OpenVocabularyLayer(),
            ActionRecognitionLayer(),
            FaceIdentityLayer(),
            FaceAttributesLayer(),
            AgeGenderLayer()
        ]

        // Audio and speech.
        layers += [
            VoiceActivityLayer(),
            SoundEventLayer(),
            NoiseProfileLayer(),
            TranscriptionLayer(),
            ProsodyLayer(),
            SpeakerDiarizationLayer()
        ]

        // Language.
        layers += [
            SentimentLayer(),
            EntityLayer(),
            KeywordLayer(),
            LanguageIDLayer(),
            // Apple's own on-device language model and translator — no download.
            SummarizationLayer(),
            QuestionAnsweringLayer(),
            OnDeviceTranslationLayer(),
            TextClassificationLayer()
        ]
        layers += LanguageLayerGaps.all()
        layers += AudioLayerGaps.all()

        // Multimodal — the local fusions first, the ones that leave the device last.
        layers += [
            LiveCaptionLayer(),
            AudioVisualFusionLayer(),
            AudioVisualAnomalyLayer(),
            SceneDescriptionLayer(),
            GroundingLayer(),
            CrossModalRetrievalLayer()
        ]
        layers += MultimodalGaps.all()

        // Sensors.
        layers += [
            MotionSensorLayer(),
            DepthLayer(),
            ThermalLayer()
        ]

        // Analytics.
        layers += [
            ZoneOccupancyLayer(),
            LineCrossingLayer(),
            HeatmapLayer(),
            BehaviourFlagsLayer(),
            TrendLayer()
        ]

        // Privacy.
        layers += [
            PrivacyBlurLayer(),
            RegionRedactionLayer()
        ]

        // Sports science. Registered with everything else, but kept in its own
        // group so the layer list never shows these alongside the sentry layers.
        layers += [
            CourtFinderLayer(),
            PlayerSkeletonLayer(),
            StrokeNameLayer(),
            CourtMovementLayer(),
            StrokeFormLayer(),
            BallLayer(),
            BallHeatLayer()
        ]

        // The CLIP vocabulary is built from the bundled merge list; doing it here
        // keeps it off the first frame that needs it.
        CLIPTokenizer.shared.load()
        LayerRegistry.shared.register(layers)
        // Anything downloaded on a previous run is loaded now, so a layer the
        // operator already paid the download for is warm at launch.
        for id in ModelStore.manifest.keys { ModelStore.shared.loadIfPresent(id) }
        // Window watch is meant to work whenever a window is in view, without
        // being hunted down first. Switched on once; turning it off sticks.
        let introduced = "windowWatch.introduced"
        if !UserDefaults.standard.bool(forKey: introduced), !Settings.shared.sportsMode {
            UserDefaults.standard.set(true, forKey: introduced)
            LayerRegistry.shared.setActive("window.watch", true)
        }
        // Sport mode runs all of its layers; nothing in it needs choosing.
        if Settings.shared.sportsMode { LayerRegistry.shared.startSport() }
        LayerGeometry.shared.refreshCaches()
        EventLog.action("layers.registered", [
            "total": layers.count,
            "usable": layers.filter { $0.availability.isUsable }.count,
            "active": LayerRegistry.shared.activeIDs.count
        ])
    }
}
