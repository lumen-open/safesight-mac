// SPDX-License-Identifier: Apache-2.0
// Every name the app's Swift code uses to find or label something of its own, in one place: development switches,
// the keeper's launch file, work queues, settings keys and file names. A team that renames the project changes them
// here (docs/HANDOVER.md, "Rebranding"). The product's name lives in AppText, the version in BuildInfo.
//
// Not here, because they are chosen elsewhere: the bundle identifier (an argument to tools/make-app.sh, written into
// packaging/Info.plist), the executables' and packages' names (Package.swift, keeper/Cargo.toml), and the format tags
// inside data (`SSMK`, `SM`, `kestrel-*`), which identify file and wire formats, not the brand. Apple's own names
// (com.apple.*) stay where they are used.
//
// A test keeps every value here exactly as it was before it moved: changing one is a deliberate, reviewed change.

public enum Identifiers {
    /// The stem every own identifier is built on.
    public static let stem = "safesightmac"

    /// Development switches, read from the environment. Package.swift reads the build flags itself (a package
    /// manifest cannot import this module); a test checks it names the same ones.
    public enum Switch {
        /// Lab builds: the stand-in, its hook and the lab event log (`SAFESIGHTMAC_LAB=1 swift build`).
        public static let lab = "SAFESIGHTMAC_LAB"
        /// The Testing edition (`SAFESIGHTMAC_TESTING=1`).
        public static let testing = "SAFESIGHTMAC_TESTING"
        /// Lab builds only: another models folder.
        public static let models = "SAFESIGHTMAC_MODELS"
        /// `overlays` selects the pivot cover form; the canvas is the default.
        public static let coverForm = "SAFESIGHTMAC_COVER_FORM"
    }

    #if !SAFESIGHTMAC_TESTING
    /// The keeper's launch file, `<rd>.safesightmac.keeper.plist` (lab: `<rd>.safesightmac.lab.keeper.plist`). Any
    /// reverse-domain prefix is accepted until the identity is frozen (PracticeState). Lower case: names are compared
    /// lower-cased. The Testing edition has no keeper check, so it has no keeper names either.
    public enum Keeper {
        public static let launchFile = "safesightmac.keeper.plist"
        public static let labLaunchFile = "safesightmac.lab.keeper.plist"
    }
    #endif

    /// Labels of the app's own work queues, as they appear in a sample or a crash log.
    public enum Queue {
        public static let judge = "safesightmac.judge"
        /// Followed by the display's ID.
        public static let capturePrefix = "safesightmac.capture."
        public static let labLog = "safesightmac.lab.log"
        public static let testingWatchdog = "safesightmac.testing.watchdog"
    }

    /// Keys in the app's own settings (UserDefaults).
    public enum Setting {
        /// The detector rule the owner chose (DetectorRule's raw value).
        public static let detectorRule = "detectorRule"
        /// Whether macOS's Screen Recording question has been asked once.
        public static let askedForScreenRecording = "askedForScreenRecording"
    }

    /// File and folder names inside the app or its own folders.
    public enum File {
        /// The models folder inside the app's Resources.
        public static let modelsFolder = "models"
        /// The licence notices folder inside the app's Resources (copied there by tools/make-app.sh).
        public static let noticesFolder = "notices"
        #if SAFESIGHTMAC_LAB
        /// Lab builds only: the event log, in the app's Application Support folder.
        public static let labEventLog = "lab-events.log"
        #endif
    }
}
