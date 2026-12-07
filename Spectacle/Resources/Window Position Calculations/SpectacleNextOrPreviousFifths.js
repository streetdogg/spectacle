var SpectacleNextOrPreviousFifths = (function () {
    var findNextFifth = function(windowRect, visibleFrameOfDestinationScreen) {
        var fifths = fifthsFromVisibleFrameOfScreen(visibleFrameOfDestinationScreen);
        var result = fifths[0];
        for (var i = 0; i < fifths.length; i++) {
            var fifth = fifths[i];
            if (SpectacleCalculationHelpers.rectCenteredWithinRect(fifth, windowRect)) {
                var j = i;
                if (++j >= fifths.length) {
                    j = 0;
                }
                result = fifths[j];
                break;
            }
        }
        return result;
    };
    var findPreviousFifth = function(windowRect, visibleFrameOfDestinationScreen) {
        var fifths = fifthsFromVisibleFrameOfScreen(visibleFrameOfDestinationScreen);
        var result = fifths[fifths.length - 1];
        for (var i = 0; i < fifths.length; i++) {
            var fifth = fifths[i];
            if (SpectacleCalculationHelpers.rectCenteredWithinRect(fifth, windowRect)) {
                var j = i;
                if (--j < 0) {
                    j = fifths.length - 1;
                }
                result = fifths[j];
                break;
            }
        }
        return result;
    };
    var fifthsFromVisibleFrameOfScreen = function(visibleFrameOfDestinationScreen) {
        var twoFifthsWidth = Math.floor(visibleFrameOfDestinationScreen.width * 2 / 5.0);
        var threeFifthsWidth = Math.floor(visibleFrameOfDestinationScreen.width * 3 / 5.0);

        var leftTwoFifths = SpectacleCalculationHelpers.copyRect(visibleFrameOfDestinationScreen);
        leftTwoFifths.width = twoFifthsWidth;

        var leftThreeFifths = SpectacleCalculationHelpers.copyRect(visibleFrameOfDestinationScreen);
        leftThreeFifths.width = threeFifthsWidth;

        var centerThreeFifths = SpectacleCalculationHelpers.copyRect(visibleFrameOfDestinationScreen);
        centerThreeFifths.width = threeFifthsWidth;
        centerThreeFifths.x = visibleFrameOfDestinationScreen.x + Math.floor((visibleFrameOfDestinationScreen.width - threeFifthsWidth) / 2.0);

        var rightThreeFifths = SpectacleCalculationHelpers.copyRect(visibleFrameOfDestinationScreen);
        rightThreeFifths.width = threeFifthsWidth;
        rightThreeFifths.x = visibleFrameOfDestinationScreen.x + visibleFrameOfDestinationScreen.width - threeFifthsWidth;

        var rightTwoFifths = SpectacleCalculationHelpers.copyRect(visibleFrameOfDestinationScreen);
        rightTwoFifths.width = twoFifthsWidth;
        rightTwoFifths.x = visibleFrameOfDestinationScreen.x + visibleFrameOfDestinationScreen.width - twoFifthsWidth;

        return [
            leftTwoFifths,
            leftThreeFifths,
            centerThreeFifths,
            rightThreeFifths,
            rightTwoFifths,
        ];
    };
    return {
        findNextFifth: findNextFifth,
        findPreviousFifth: findPreviousFifth,
    };
})();
