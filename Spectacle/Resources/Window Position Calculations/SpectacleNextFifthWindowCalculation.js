windowPositionCalculationRegistry.registerWindowPositionCalculationWithAction(function (windowRect, visibleFrameOfSourceScreen, visibleFrameOfDestinationScreen) {
    return SpectacleNextOrPreviousFifths.findNextFifth(windowRect, visibleFrameOfDestinationScreen);
}, "SpectacleWindowActionNextFifth");
