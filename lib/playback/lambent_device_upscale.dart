import 'package:flutter/foundation.dart';

/// What runs on this device right now for the plan's client steps
/// (`LambentEnhancement.clientSteps`): "Auto HDR", "AI upscale" (the Neural
/// Engine), "Shader upscale" or two of them ("Auto HDR · Shader upscale"),
/// from the iPad's and Apple TV's native player (LambentHDRLift.swift's
/// `lambentUpscale` event) or Android's (Media3VideoView.kt's);
/// [lambentDeviceNotNeeded] when the plan asked but
/// nothing was worth doing here; null before it has decided. The player's chip and
/// enhancement panel show it.
final lambentDeviceUpscale = ValueNotifier<String?>(null);

/// Which Auto HDR network lifts the picture on this device ("Salutu",
/// "16 tables"), from Apple's native player; null when none does or the player
/// does not say.
final lambentDeviceHdrNetwork = ValueNotifier<String?>(null);

/// The panel's word when the plan asked but nothing runs here (AVPlayer shows
/// the picture); the chip leaves it out. LambentClientUpscale.notNeeded.
const lambentDeviceNotNeeded = 'Not needed';

/// Its word when the plan asked but the player has no pictures to work on, from
/// Apple's native player. LambentClientUpscale.unavailable.
const lambentDeviceUnavailable = 'Not available for this video';

/// Whether [work] (a [lambentDeviceUpscale] value) names work this device does.
bool lambentDeviceWorks(String? work) =>
    work != null &&
    work != lambentDeviceNotNeeded &&
    work != lambentDeviceUnavailable;
