import 'dart:math' as math;

double smoothStep(double low, double high, double value) {
  final t = ((value - low) / (high - low)).clamp(0.0, 1.0);
  return t * t * (3.0 - 2.0 * t);
}

/// Exact closed-form damped harmonic oscillator for one axis.
/// Handles under-damped (`zeta < 1`), critically damped (`|zeta - 1| <= 1e-4`),
/// and over-damped (`zeta > 1`) regimes with exact position and velocity.
class AnalyticSpringAxis {
  AnalyticSpringAxis({
    required this.from,
    required this.to,
    this.initialVelocity = 0.0,
    required this.zeta,
    required this.omega,
  }) : _d = from - to,
       _v = initialVelocity,
       _z = zeta,
       _w = math.max(omega, 1e-4),
       _a = zeta * math.max(omega, 1e-4) {
    if ((_z - 1.0).abs() <= 1e-4) {
      _regime = 1;
      _wd = _w;
      _rSlow = -_w;
      _rFast = -_w;
      _cSlow = 0.0;
      _cFast = 0.0;
    } else if (_z < 1.0) {
      _regime = 0;
      _wd = _w * math.sqrt(math.max(0.0, 1.0 - _z * _z));
      _rSlow = -_a;
      _rFast = -_a;
      _cSlow = 0.0;
      _cFast = 0.0;
    } else {
      _regime = 2;
      _wd = _w * math.sqrt(math.max(0.0, _z * _z - 1.0));
      _rSlow = -_a + _wd;
      _rFast = -_a - _wd;
      final den = _rSlow - _rFast;
      _cSlow = (_v - _rFast * _d) / den;
      _cFast = _d - _cSlow;
    }
  }

  final double from;
  final double to;
  final double initialVelocity;
  final double zeta;
  final double omega;

  final double _d;
  final double _v;
  final double _z;
  final double _w;
  final double _a;
  late final int _regime;
  late final double _wd;
  late final double _rSlow;
  late final double _rFast;
  late final double _cSlow;
  late final double _cFast;

  double positionAt(double t) {
    switch (_regime) {
      case 0:
        final e = math.exp(-_a * t);
        return to +
            e *
                (_d * math.cos(_wd * t) +
                    ((_v + _a * _d) / _wd) * math.sin(_wd * t));
      case 1:
        final e = math.exp(-_w * t);
        return to + e * (_d + (_v + _w * _d) * t);
      default:
        return to + _cSlow * math.exp(_rSlow * t) + _cFast * math.exp(_rFast * t);
    }
  }

  double velocityAt(double t) {
    switch (_regime) {
      case 0:
        final e = math.exp(-_a * t);
        return e *
            (_v * math.cos(_wd * t) -
                ((_a * _v + _w * _w * _d) / _wd) * math.sin(_wd * t));
      case 1:
        final e = math.exp(-_w * t);
        return e * (_v - _w * (_v + _w * _d) * t);
      default:
        return _cSlow * _rSlow * math.exp(_rSlow * t) +
            _cFast * _rFast * math.exp(_rFast * t);
    }
  }
}

/// Dynamic closed-form spring stepped by frame delta time, supporting live
/// retuning while preserving exact position and velocity.
class DampedSpring {
  DampedSpring({
    required double initial,
    required this.target,
    this.omega = 28.0,
    this.zeta = 0.78,
    this.posEps = 0.25,
    this.velEps = 3.0,
  }) : value = initial;

  double value;
  double target;
  double velocity = 0.0;
  double omega;
  double zeta;
  final double posEps;
  final double velEps;

  void tune(double newOmega, double newZeta) {
    omega = newOmega;
    zeta = newZeta;
  }

  void snapTo(double v) {
    value = v;
    target = v;
    velocity = 0.0;
  }

  bool get isSettled =>
      (value - target).abs() < posEps && velocity.abs() < velEps;

  /// Advances by [dtSec] and returns true when settled.
  bool step(double dtSec) {
    if (value == target && velocity == 0) return true;
    final axis = AnalyticSpringAxis(
      from: value,
      to: target,
      initialVelocity: velocity,
      zeta: zeta,
      omega: omega,
    );
    value = axis.positionAt(dtSec);
    velocity = axis.velocityAt(dtSec);
    if (isSettled) {
      value = target;
      velocity = 0.0;
      return true;
    }
    return false;
  }
}

/// ColorOS 17 `COUITouchMotionAnimator` physics model:
/// asymptotic 2D rubber band + area-conserving stretch/squeeze (`sx * sy == 1`).
class CouiTouchMotionPhysics {
  const CouiTouchMotionPhysics._();

  static const double dragOmega = 41.89; // 2π / 0.15s
  static const double dragZeta = 0.85;
  static const double handUpOmega = 14.96; // 2π / 0.42s
  static const double handUpZeta = 0.42; // jelly rebound

  static const double rubberMaxDp = 18.0;
  static const double rubberCurveRatio = 0.20;
  static const double deformMaxDp = 160.0;
  static const double deformCurveRatio = 0.50;
  static const double deformMaxScale = 1.11;

  static double rubberBand(
    double offset,
    double curveRatio,
    double maxDistance,
  ) {
    if (!offset.isFinite || maxDistance <= 0 || curveRatio <= 0) return 0.0;
    final sign = offset < 0 ? -1.0 : (offset > 0 ? 1.0 : 0.0);
    return (1.0 - 1.0 / (curveRatio * offset.abs() / maxDistance + 1.0)) *
        maxDistance *
        sign;
  }

  /// Area-conserving stretch along drag vector and transverse squeeze (`sx * sy == 1`).
  static (double sx, double sy) deformScale(
    double dx,
    double dy,
    double maxDeform, {
    double maxScale = deformMaxScale,
  }) {
    final ax = dx.abs();
    final ay = dy.abs();
    final total = ax + ay;
    if (total <= 1e-4 || maxDeform <= 1.0 || maxScale <= 1.0) {
      return (1.0, 1.0);
    }
    final hx =
        (rubberBand(ax, deformCurveRatio, maxDeform) / maxDeform) *
            (maxScale - 1.0) +
        1.0;
    final hy = 1.0 / hx;
    final vy =
        (rubberBand(ay, deformCurveRatio, maxDeform) / maxDeform) *
            (maxScale - 1.0) +
        1.0;
    final vx = 1.0 / vy;
    if (ay <= 1e-4) return (hx, hy);
    if (ax <= 1e-4) return (vx, vy);
    final wx = ax / total;
    final wy = ay / total;
    return (
      math.exp(math.log(hx) * wx + math.log(vx) * wy),
      math.exp(math.log(hy) * wx + math.log(vy) * wy),
    );
  }
}

double _tanh(double x) {
  if (x > 20.0) return 1.0;
  if (x < -20.0) return -1.0;
  final e2x = math.exp(2.0 * x);
  return (e2x - 1.0) / (e2x + 1.0);
}

/// Render-only pose of one photo cell in the Duffing multi-select grid.
class CellMotionPose {
  const CellMotionPose({
    this.offsetXDp = 0.0,
    this.offsetYDp = 0.0,
    this.scale = 1.0,
    this.tiltDegrees = 0.0,
    this.lift = 0.0,
    this.elevationDp = 0.0,
    this.zIndex = 0.0,
  });

  final double offsetXDp;
  final double offsetYDp;
  final double scale;
  final double tiltDegrees;
  final double lift;
  final double elevationDp;
  final double zIndex;

  static const CellMotionPose rest = CellMotionPose();
}

/// Per-cell spring with active linear magnetic tracking and nonlinear Duffing
/// cubic-hardening rubber-band rebound on release.
class CellLiftSpring {
  double offsetXDp = 0.0;
  double offsetYDp = 0.0;
  double lift = 0.0;
  double tiltDegrees = 0.0;

  double velocityXDpS = 0.0;
  double velocityYDpS = 0.0;
  double liftVelocity = 0.0;
  double tiltVelocityDegS = 0.0;

  bool isActive = false;

  double _targetOffsetXDp = 0.0;
  double _targetOffsetYDp = 0.0;
  double _targetLift = 0.0;
  double _targetTiltDegrees = 0.0;

  static const double maxTugDp = 14.5;
  static const double tugSoftScaleDp = 23.0;
  static const double dragTugGain = 0.46;
  static const double velocityTugGain = 0.013;

  static const double maxRollDeg = 5.2;
  static const double rollFullSpeedDpS = 820.0;

  static const double omegaActive = 40.0;
  static const double zetaActive = 0.85;
  static const double omegaRebound = 28.0;
  static const double zetaRebound = 0.52;
  static const double reboundZetaCoreBoost = 0.20;
  static const double reboundCoreDp = 2.5;
  static const double reboundCubicBeta = 1.05;
  static const double reboundRefDp = 8.5;
  static const double reboundTiltBeta = 0.85;
  static const double reboundTiltRefDeg = 3.2;
  static const double maxHardeningRatio = 3.5;
  static const double omegaLiftRebound = 30.0;
  static const double zetaLiftRebound = 0.70;

  static const double liftScaleGain = 0.06;
  static const double liftElevationDp = 10.0;

  static const double restOffsetDp = 0.05;
  static const double restLift = 0.002;
  static const double restTiltDeg = 0.02;
  static const double restSpeedDpS = 0.6;
  static const double restLiftRate = 0.03;
  static const double restTiltRateDegS = 0.3;

  void activate() => isActive = true;

  void release() {
    isActive = false;
    _targetOffsetXDp = 0.0;
    _targetOffsetYDp = 0.0;
    _targetLift = 0.0;
    _targetTiltDegrees = 0.0;
  }

  void setTargets(double xDp, double yDp, double liftTarget, double tiltDeg) {
    _targetOffsetXDp = xDp;
    _targetOffsetYDp = yDp;
    _targetLift = liftTarget;
    _targetTiltDegrees = tiltDeg;
  }

  void step(double hSeconds) {
    if (isActive) {
      const stiffness = omegaActive * omegaActive;
      const damping = 2.0 * zetaActive * omegaActive;
      velocityXDpS +=
          (stiffness * (_targetOffsetXDp - offsetXDp) - damping * velocityXDpS) *
          hSeconds;
      offsetXDp += velocityXDpS * hSeconds;
      velocityYDpS +=
          (stiffness * (_targetOffsetYDp - offsetYDp) - damping * velocityYDpS) *
          hSeconds;
      offsetYDp += velocityYDpS * hSeconds;
      liftVelocity +=
          (stiffness * (_targetLift - lift) - damping * liftVelocity) * hSeconds;
      lift += liftVelocity * hSeconds;
      tiltVelocityDegS +=
          (stiffness * (_targetTiltDegrees - tiltDegrees) -
              damping * tiltVelocityDegS) *
          hSeconds;
      tiltDegrees += tiltVelocityDegS * hSeconds;
      return;
    }

    final r2 = offsetXDp * offsetXDp + offsetYDp * offsetYDp;
    final normR2 = (r2 / (reboundRefDp * reboundRefDp)).clamp(
      0.0,
      maxHardeningRatio,
    );
    final hardening = 1.0 + reboundCubicBeta * normR2;
    final coreBoost =
        reboundZetaCoreBoost * math.exp(-r2 / (reboundCoreDp * reboundCoreDp));
    final zetaXY = zetaRebound + coreBoost;
    final kXY = omegaRebound * omegaRebound * hardening;
    final dXY = 2.0 * zetaXY * omegaRebound;

    velocityXDpS += (-kXY * offsetXDp - dXY * velocityXDpS) * hSeconds;
    offsetXDp += velocityXDpS * hSeconds;
    velocityYDpS += (-kXY * offsetYDp - dXY * velocityYDpS) * hSeconds;
    offsetYDp += velocityYDpS * hSeconds;

    const kLift = omegaLiftRebound * omegaLiftRebound;
    const dLift = 2.0 * zetaLiftRebound * omegaLiftRebound;
    liftVelocity += (-kLift * lift - dLift * liftVelocity) * hSeconds;
    lift += liftVelocity * hSeconds;

    final tNorm2 = ((tiltDegrees * tiltDegrees) /
            (reboundTiltRefDeg * reboundTiltRefDeg))
        .clamp(0.0, maxHardeningRatio);
    final kTilt = omegaRebound * omegaRebound * (1.0 + reboundTiltBeta * tNorm2);
    const dTilt = 2.0 * (zetaRebound + 0.08) * omegaRebound;
    tiltVelocityDegS += (-kTilt * tiltDegrees - dTilt * tiltVelocityDegS) * hSeconds;
    tiltDegrees += tiltVelocityDegS * hSeconds;
  }

  bool get isAtTarget =>
      (offsetXDp - _targetOffsetXDp).abs() <= restOffsetDp &&
      (offsetYDp - _targetOffsetYDp).abs() <= restOffsetDp &&
      (lift - _targetLift).abs() <= restLift &&
      (tiltDegrees - _targetTiltDegrees).abs() <= restTiltDeg &&
      velocityXDpS.abs() <= restSpeedDpS &&
      velocityYDpS.abs() <= restSpeedDpS &&
      liftVelocity.abs() <= restLiftRate &&
      tiltVelocityDegS.abs() <= restTiltRateDegS;

  bool get isReleasedAtRest => !isActive && isAtTarget;

  CellMotionPose toPose() {
    if (isReleasedAtRest) return CellMotionPose.rest;
    final visibleLift = lift.clamp(0.0, 1.0);
    return CellMotionPose(
      offsetXDp: offsetXDp.clamp(-maxTugDp, maxTugDp),
      offsetYDp: offsetYDp.clamp(-maxTugDp, maxTugDp),
      scale: 1.0 + liftScaleGain * visibleLift,
      tiltDegrees: tiltDegrees.clamp(-maxRollDeg, maxRollDeg),
      lift: visibleLift,
      elevationDp: liftElevationDp * visibleLift,
      zIndex: isActive ? 2.0 : 1.0,
    );
  }
}

/// Pure-Dart multi-cell ripple physics controller for gallery swipe-selection.
class DuffingCellController {
  static const double trackTauS = 0.032;
  static const double idleHoldMs = 48.0;
  static const double idleTauS = 0.045;
  static const double maxCatchUpMs = 128.0;
  static const double maxSubstepMs = 1.5;
  static const int maxRetainedCells = 16;
  static const double maxRawSpeedDpS = 6000.0;

  int? activeCellId;
  final Map<int, CellLiftSpring> cells = <int, CellLiftSpring>{};
  double velocityXDpS = 0.0;
  double velocityYDpS = 0.0;

  bool _tracking = false;
  double _anchorXDp = 0.0;
  double _anchorYDp = 0.0;
  double _pointerXDp = 0.0;
  double _pointerYDp = 0.0;
  double _lastSampleXDp = 0.0;
  double _lastSampleYDp = 0.0;
  double _lastSampleMs = 0.0;
  double _lastUpdateMs = 0.0;
  bool _clockStarted = false;

  bool get hasRunningAnimations =>
      cells.values.any((spring) => !spring.isAtTarget) ||
      (activeCellId != null &&
          (velocityXDpS.abs() > CellLiftSpring.restSpeedDpS ||
              velocityYDpS.abs() > CellLiftSpring.restSpeedDpS));

  void begin(int cellId, double xDp, double yDp, double atMs) {
    _advanceTo(atMs);
    if (activeCellId != null) _releaseCell(activeCellId!);
    velocityXDpS = 0.0;
    velocityYDpS = 0.0;
    activeCellId = cellId;
    _anchorXDp = xDp;
    _anchorYDp = yDp;
    _pointerXDp = xDp;
    _pointerYDp = yDp;
    _lastSampleXDp = xDp;
    _lastSampleYDp = yDp;
    _lastSampleMs = atMs;
    _tracking = true;
    if (!_clockStarted) {
      _lastUpdateMs = atMs;
      _clockStarted = true;
    }
    _activateCell(cellId);
    _refreshActiveTargets();
  }

  void move(int? hoveredCellId, double xDp, double yDp, double atMs) {
    _advanceTo(atMs);
    _samplePointer(xDp, yDp, atMs);
    final current = activeCellId;
    if (hoveredCellId == null) {
      if (current != null) {
        _releaseCell(current);
        activeCellId = null;
      }
    } else if (hoveredCellId != current) {
      if (current != null) _releaseCell(current);
      activeCellId = hoveredCellId;
      _anchorXDp = xDp;
      _anchorYDp = yDp;
      _activateCell(hoveredCellId);
    } else {
      _activateCell(hoveredCellId);
    }
    _refreshActiveTargets();
  }

  void advance(double atMs) => _advanceTo(atMs);

  void end(double atMs) {
    _advanceTo(atMs);
    if (activeCellId != null) {
      _releaseCell(activeCellId!);
      activeCellId = null;
    }
    _tracking = false;
    velocityXDpS = 0.0;
    velocityYDpS = 0.0;
  }

  CellMotionPose poseFor(int cellId) => cells[cellId]?.toPose() ?? CellMotionPose.rest;

  void _samplePointer(double xDp, double yDp, double atMs) {
    if (atMs < _lastSampleMs) return;
    _pointerXDp = xDp;
    _pointerYDp = yDp;
    final dtMs = atMs - _lastSampleMs;
    if (dtMs <= 0.0) {
      _lastSampleXDp = xDp;
      _lastSampleYDp = yDp;
      return;
    }
    final dtS = dtMs * 0.001;
    final rawX = ((xDp - _lastSampleXDp) / dtS).clamp(
      -maxRawSpeedDpS,
      maxRawSpeedDpS,
    );
    final rawY = ((yDp - _lastSampleYDp) / dtS).clamp(
      -maxRawSpeedDpS,
      maxRawSpeedDpS,
    );
    final alpha = 1.0 - math.exp(-dtS / trackTauS);
    velocityXDpS += (rawX - velocityXDpS) * alpha;
    velocityYDpS += (rawY - velocityYDpS) * alpha;
    _lastSampleXDp = xDp;
    _lastSampleYDp = yDp;
    _lastSampleMs = atMs;
  }

  void _advanceTo(double atMs) {
    if (!_clockStarted) {
      _lastUpdateMs = atMs;
      _clockStarted = true;
      return;
    }
    final rawDtMs = atMs - _lastUpdateMs;
    if (rawDtMs <= 0.0) return;
    final gapBefore = _tracking ? math.max(0.0, _lastUpdateMs - _lastSampleMs) : 0.0;
    if (cells.isEmpty) {
      if (_tracking) _decayVelocity(gapBefore, gapBefore + rawDtMs);
      _lastUpdateMs = atMs;
      return;
    }
    final budgetMs = math.min(rawDtMs, maxCatchUpMs);
    if (_tracking && rawDtMs > budgetMs) {
      _decayVelocity(gapBefore + budgetMs, gapBefore + rawDtMs);
    }
    var remaining = budgetMs;
    var elapsed = 0.0;
    while (remaining > 0.0) {
      final hMs = math.min(remaining, maxSubstepMs);
      if (_tracking) _decayVelocity(gapBefore + elapsed, gapBefore + elapsed + hMs);
      _refreshActiveTargets();
      final hS = hMs * 0.001;
      for (final spring in cells.values) {
        spring.step(hS);
      }
      elapsed += hMs;
      remaining -= hMs;
    }
    _lastUpdateMs = atMs;
    cells.removeWhere((_, spring) => spring.isReleasedAtRest);
  }

  void _decayVelocity(double gapStartMs, double gapEndMs) {
    if (gapEndMs <= idleHoldMs) return;
    final decayFrom = math.max(gapStartMs, idleHoldMs);
    final decayMs = gapEndMs - decayFrom;
    if (decayMs <= 0.0) return;
    final decay = math.exp(-(decayMs * 0.001) / idleTauS);
    velocityXDpS *= decay;
    velocityYDpS *= decay;
  }

  void _refreshActiveTargets() {
    final id = activeCellId;
    if (id == null) return;
    final spring = cells[id];
    if (spring == null) return;
    final dragX = _pointerXDp - _anchorXDp;
    final dragY = _pointerYDp - _anchorYDp;
    double tug(double signal) =>
        CellLiftSpring.maxTugDp * _tanh(signal / CellLiftSpring.tugSoftScaleDp);
    spring.setTargets(
      tug(dragX * CellLiftSpring.dragTugGain +
          velocityXDpS * CellLiftSpring.velocityTugGain),
      tug(dragY * CellLiftSpring.dragTugGain +
          velocityYDpS * CellLiftSpring.velocityTugGain),
      1.0,
      CellLiftSpring.maxRollDeg *
          (velocityXDpS / CellLiftSpring.rollFullSpeedDpS).clamp(-1.0, 1.0),
    );
  }

  void _activateCell(int cellId) {
    var spring = cells[cellId];
    if (spring == null) {
      if (cells.length >= maxRetainedCells) {
        final inactiveKey = cells.entries
            .where((e) => !e.value.isActive)
            .map((e) => e.key)
            .firstOrNull;
        cells.remove(inactiveKey ?? cells.keys.first);
      }
      spring = CellLiftSpring();
      cells[cellId] = spring;
    }
    spring.activate();
  }

  void _releaseCell(int cellId) {
    final spring = cells[cellId];
    if (spring == null) return;
    spring.release();
    if (spring.isReleasedAtRest) cells.remove(cellId);
  }
}
