//
//  FLEXingPrefsConfig.m
//  FLEXingPrefs
//
//  Compiles the shared preference helpers into this bundle. Building the shared
//  implementation through a local translation unit keeps Theos' object paths
//  inside this subproject while guaranteeing the Settings pane and the tweak use
//  the exact same preference file, key names and defaults.
//

#import "../Shared/FLEXingConfig.m"
