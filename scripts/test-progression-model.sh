#!/bin/bash
# Runs model and app/sync regression tests on macOS, without CoreSimulator or ChefKit.
# Extra arguments go to swift test, e.g. --filter FixtureExportTests.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
from pathlib import Path
import shutil
root = Path('build/progression-model-tests')
# Clear generated sources, keeping only SwiftPM's build cache between runs.
shutil.rmtree(root / 'Sources', ignore_errors=True)
shutil.rmtree(root / 'Tests', ignore_errors=True)
(root / 'Sources/Walkies').mkdir(parents=True, exist_ok=True)
(root / 'Tests/WalkiesTests').mkdir(parents=True, exist_ok=True)
(root / 'Package.swift').write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "WalkiesModelTests", platforms: [.macOS(.v15)], targets: [
    .target(name: "Walkies", resources: [.process("Lore")]),
    .testTarget(name: "WalkiesTests", dependencies: ["Walkies"])
])
''')
for name in ['Progression', 'Geo', 'HexGrid', 'City', 'Walk', 'WalkStage', 'Boundary', 'Lore', 'WalkRecap', 'WalkVideoPlan', 'WalkVideoAudio', 'LevelMeter', 'Team', 'SecretsBook', 'Mist', 'ServerLore', 'AutoPlaces', 'AroundYou']:
    shutil.copy(f'Walkies/Model/{name}.swift', root / 'Sources/Walkies')
shutil.copytree('Walkies/Lore', root / 'Sources/Walkies/Lore', dirs_exist_ok=True)
# SwiftPM keeps resources in its own bundle rather than the iOS app bundle.
lore = root / 'Sources/Walkies/Lore.swift'
lore.write_text(lore.read_text().replace('Bundle.main', 'Bundle.module'))
# Compile the actual renderer on macOS too, so team caching/Canvas changes don't
# escape typechecking when CoreSimulator is unavailable.
for name in ['Clouds', 'CloudScene', 'CloudProjection', 'CloudBakeMath', 'WorldClouds', 'TrailLayout']:
    shutil.copy(f'Walkies/Views/{name}.swift', root / 'Sources/Walkies')
(root / 'Sources/Walkies/SplitMix64.swift').unlink(missing_ok=True)
art = Path('Walkies/Views/CosmeticArt.swift').read_text()
(root / 'Sources/Walkies/CosmeticArt.swift').write_text(art[:art.index('/// Retains')])
colours = Path('Walkies/Views/TeamsView.swift').read_text()
colours = colours[colours.index('extension Color {'):colours.index('enum TeamSheet')]
(root / 'Sources/Walkies/TeamColours.swift').write_text('import SwiftUI\n' + colours)
# Where a tapped push opens (AppModel) and the push token sync hands over (Sync): the
# rest of Notifier.swift shows notifications, which is iOS only and stubbed.
notifier = Path('Walkies/Services/Notifier.swift').read_text()
(root / 'Sources/Walkies/PushTokens.swift').write_text('import Foundation\n' + notifier[notifier.index('/// Where tapping a push'):])
# Exercise the actual app integration and sync on macOS too. Sensors and the
# notification/account UI are stubbed; networking uses a URLProtocol test server.
for name in ['Store', 'Sync', 'Convex', 'OSMClient', 'CachedPlaceData', 'CityBuilder', 'TeamsAPI', 'TrackerTrace', 'WalkVideoSnapshot', 'WalkVideoWriterWait', 'AppStartup', 'FirstUnlock']:
    shutil.copy(f'Walkies/Services/{name}.swift', root / 'Sources/Walkies')
shutil.copy('Walkies/AppModel.swift', root / 'Sources/Walkies')
shutil.copy('scripts/progression-test-support/Platform.swift', root / 'Sources/Walkies')
for name in ['ModelFixesTests', 'AlwaysOnRideTests', 'RideRelaunchTests', 'WalkLifecycleTests', 'WalkBoundaryTests', 'ExplicitEndTests', 'WalkDiagnosticsTests', 'StartupTests', 'StoreTests', 'StoreFailureTests', 'SyncRecoveryTests', 'SealedWalkTests', 'StepTests', 'ProgressionTests', 'WalkRecapTests', 'WalkVideoPlanTests', 'WalkVideoSnapshotTests', 'WalkVideoWriterWaitTests', 'LevelMeterTests', 'ProgressionIntegrationTests', 'TeamTests', 'CloudTests', 'TrailLayoutTests', 'CoverageTests', 'HexGridTests', 'WorldGridResetTests', 'LoreTests', 'SecretsBookTests', 'SyncSafetyTests', 'RandomSyncTests', 'FixtureExportTests', 'WalkableRuleTests', 'MistTests']:
    shutil.copy(f'WalkiesTests/{name}.swift', root / 'Tests/WalkiesTests')
print('macOS model suites: ' + ', '.join(p.stem for p in sorted((root / 'Tests/WalkiesTests').glob('*.swift'))))
print('Native-only coverage: ModelFixesTests.anAutomaticPauseKeepsTheSameWalkAndResumesCoverage, StationaryFenceTests (run in iOS host)')
# CloudTests builds its suburbs from these.
shutil.copy('TestSupport/CloudFixtures.swift', root / 'Tests/WalkiesTests')
PY
export WALKIES_FIXTURES_IN="${WALKIES_FIXTURES_IN:-$PWD/shared/fixtures/android}"
export WALKIES_LIFECYCLE_FIXTURES="$PWD/shared/fixtures/walk-lifecycle.json"
export WALKIES_STAGE_TABLE="$PWD/shared/fixtures/walk-stages.json"
export WALKIES_TEST_ROOT="$PWD/build/progression-test-data"
export CLANG_MODULE_CACHE_PATH="$PWD/build/module-cache"
swift test --disable-sandbox --package-path build/progression-model-tests \
    --scratch-path build/progression-model-tests/.build \
    -Xswiftc -default-isolation -Xswiftc MainActor -Xswiftc -strict-concurrency=complete "$@" 2>&1 | tee build/progression-model-tests/test-output.log
# SwiftPM returns success for a misspelled filter. That must not pass a regression gate.
python3 - <<'PY_CHECK'
from pathlib import Path
import sys
output = Path('build/progression-model-tests/test-output.log').read_text()
if 'Test run with 0 tests passed' in output or 'No matching test cases were run' in output:
    sys.exit('No model tests matched. Check the filter and included suites.')
PY_CHECK
