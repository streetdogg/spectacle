#import <Expecta/Expecta.h>
#import <Specta/Specta.h>

#import "SpectacleWindowPositionCalculationResult.h"
#import "SpectacleWindowPositionCalculator.h"

SpecBegin(SpectaclePreviousFifthWindowCalculation)
describe(@"SpectaclePreviousFifthWindowCalculation", ^{
  CGRect visibleFrameSourceScreen = CGRectMake(0.0f, 4.0f, 1440.0f, 873.0f);
  CGRect visibleFrameDestinationScreen = CGRectMake(0.0f, 4.0f, 1440.0f, 873.0f);
  SpectacleWindowPositionCalculator *windowPositionCalculator = [[SpectacleWindowPositionCalculator alloc] initWithErrorHandler:^(NSString *message) {
    EXP_failure(message);
  }];

  it(@"should start at the right two-fifths of the screen from an arbitrary position", ^{
    SpectacleWindowPositionCalculationResult *result = [windowPositionCalculator calculateWindowRect:CGRectMake(165.0f, 245.0f, 564.0f, 384.0f)
                                                                          visibleFrameOfSourceScreen:visibleFrameSourceScreen
                                                                     visibleFrameOfDestinationScreen:visibleFrameDestinationScreen
                                                                                              action:kSpectacleWindowActionPreviousFifth];
    expect(result.windowRect).to.equal(CGRectMake(864.0f, 4.0f, 576.0f, 873.0f));
  });

  it(@"should move from right two-fifths to right three-fifths", ^{
    SpectacleWindowPositionCalculationResult *result = [windowPositionCalculator calculateWindowRect:CGRectMake(864.0f, 4.0f, 576.0f, 873.0f)
                                                                          visibleFrameOfSourceScreen:visibleFrameSourceScreen
                                                                     visibleFrameOfDestinationScreen:visibleFrameDestinationScreen
                                                                                              action:kSpectacleWindowActionPreviousFifth];
    expect(result.windowRect).to.equal(CGRectMake(576.0f, 4.0f, 864.0f, 873.0f));
  });

  it(@"should move from right three-fifths to center three-fifths", ^{
    SpectacleWindowPositionCalculationResult *result = [windowPositionCalculator calculateWindowRect:CGRectMake(576.0f, 4.0f, 864.0f, 873.0f)
                                                                          visibleFrameOfSourceScreen:visibleFrameSourceScreen
                                                                     visibleFrameOfDestinationScreen:visibleFrameDestinationScreen
                                                                                              action:kSpectacleWindowActionPreviousFifth];
    expect(result.windowRect).to.equal(CGRectMake(288.0f, 4.0f, 864.0f, 873.0f));
  });

  it(@"should move from center three-fifths to left three-fifths", ^{
    SpectacleWindowPositionCalculationResult *result = [windowPositionCalculator calculateWindowRect:CGRectMake(288.0f, 4.0f, 864.0f, 873.0f)
                                                                          visibleFrameOfSourceScreen:visibleFrameSourceScreen
                                                                     visibleFrameOfDestinationScreen:visibleFrameDestinationScreen
                                                                                              action:kSpectacleWindowActionPreviousFifth];
    expect(result.windowRect).to.equal(CGRectMake(0.0f, 4.0f, 864.0f, 873.0f));
  });

  it(@"should move from left three-fifths to left two-fifths", ^{
    SpectacleWindowPositionCalculationResult *result = [windowPositionCalculator calculateWindowRect:CGRectMake(0.0f, 4.0f, 864.0f, 873.0f)
                                                                          visibleFrameOfSourceScreen:visibleFrameSourceScreen
                                                                     visibleFrameOfDestinationScreen:visibleFrameDestinationScreen
                                                                                              action:kSpectacleWindowActionPreviousFifth];
    expect(result.windowRect).to.equal(CGRectMake(0.0f, 4.0f, 576.0f, 873.0f));
  });

  it(@"should wrap around from left two-fifths back to right two-fifths", ^{
    SpectacleWindowPositionCalculationResult *result = [windowPositionCalculator calculateWindowRect:CGRectMake(0.0f, 4.0f, 576.0f, 873.0f)
                                                                          visibleFrameOfSourceScreen:visibleFrameSourceScreen
                                                                     visibleFrameOfDestinationScreen:visibleFrameDestinationScreen
                                                                                              action:kSpectacleWindowActionPreviousFifth];
    expect(result.windowRect).to.equal(CGRectMake(864.0f, 4.0f, 576.0f, 873.0f));
  });
});
SpecEnd
