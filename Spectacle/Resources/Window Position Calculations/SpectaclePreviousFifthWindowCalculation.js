windowPositionCalculationRegistry.registerWindowPositionCalculationWithAction(function (windowRect, visibleFrameOfSourceScreen, visibleFrameOfDestinationScreen) {
    return SpectacleNextOrPreviousFifths.findPreviousFifth(windowRect, visibleFrameOfDestinationScreen);
}, "SpectacleWindowActionPreviousFifth");
