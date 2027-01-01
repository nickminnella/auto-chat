//! Turning a gesture's points into the contact reports to send, and when.

use crate::request::Point;

/// The least time between reports of a moving finger: about 60 Hz. SimulatorKit
/// drops a "dragged" message that follows another within 16 ms.
pub const STEP_MS: f64 = 17.0;
/// A contact shorter than this may not register.
const MIN_HOLD_MS: f64 = 50.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Down,
    Move,
    Up,
}

/// One report: when to send it (ms after the finger goes down) and where.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Contact {
    pub ms: f64,
    pub phase: Phase,
    pub x: f64,
    pub y: f64,
}

/// Whether a gesture is a swipe up from the home indicator.
pub fn from_bottom_edge(points: &[Point]) -> bool {
    match (points.first(), points.last()) {
        (Some(first), Some(last)) => first.y >= 0.96 && first.y - last.y > 0.05,
        _ => false,
    }
}

/// Where the finger is at `ms`, moving in straight lines between the points.
fn position(points: &[Point], ms: f64) -> (f64, f64) {
    let after = points.partition_point(|point| point.ms <= ms);
    match (after.checked_sub(1).map(|i| points[i]), points.get(after)) {
        (Some(from), Some(to)) => {
            let t = (ms - from.ms) / (to.ms - from.ms);
            (from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t)
        }
        (Some(last), None) => (last.x, last.y),
        (None, next) => next.map_or((0.0, 0.0), |point| (point.x, point.y)),
    }
}

/// The reports for a gesture. `points` must be in time order. The finger goes
/// down at the first, passes through the rest at their times and lifts at the
/// last; moves are at least `STEP_MS` apart.
pub fn plan(points: &[Point]) -> Vec<Contact> {
    let (Some(first), Some(last)) = (points.first(), points.last()) else {
        return Vec::new();
    };
    let contact = |ms: f64, phase, (x, y): (f64, f64)| Contact { ms, phase, x, y };
    let mut out = vec![contact(0.0, Phase::Down, (first.x, first.y))];
    let end = (last.ms - first.ms).max(MIN_HOLD_MS);
    let mut sent = 0.0;
    // Each point in turn, then the time the finger lifts.
    let stops = points.iter().skip(1).map(|p| p.ms - first.ms);
    for stop in stops.chain([end]) {
        let steps = ((stop - sent) / STEP_MS).floor();
        if steps < 1.0 {
            continue;
        }
        let (from, gap) = (sent, (stop - sent) / steps);
        for step in 1..=steps as u32 {
            sent = if f64::from(step) == steps {
                stop
            } else {
                from + gap * f64::from(step)
            };
            out.push(contact(
                sent,
                Phase::Move,
                position(points, first.ms + sent),
            ));
        }
    }
    let finish = (last.x, last.y);
    // A final point too close to the one before still gets its own report.
    if out.last().is_some_and(|c| (c.x, c.y) != finish) {
        sent = end.max(sent + STEP_MS);
        out.push(contact(sent, Phase::Move, finish));
    }
    out.push(contact(sent.max(end), Phase::Up, finish));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn point(x: f64, y: f64, ms: f64) -> Point {
        Point { x, y, ms }
    }

    fn check_shape(contacts: &[Contact]) {
        assert_eq!(contacts.first().unwrap().phase, Phase::Down);
        assert_eq!(contacts.last().unwrap().phase, Phase::Up);
        let moves = &contacts[..contacts.len() - 1];
        assert!(moves[1..].iter().all(|c| c.phase == Phase::Move));
        assert!(moves
            .windows(2)
            .all(|p| p[1].ms - p[0].ms >= STEP_MS - 1e-9));
    }

    #[test]
    fn a_tap_holds_still_and_lifts() {
        let contacts = plan(&[point(0.5, 0.25, 0.0), point(0.5, 0.25, 60.0)]);
        check_shape(&contacts);
        assert!(contacts.iter().all(|c| (c.x, c.y) == (0.5, 0.25)));
        assert_eq!(contacts.last().unwrap().ms, 60.0);
    }

    #[test]
    fn a_single_point_is_still_held_briefly() {
        let contacts = plan(&[point(0.1, 0.2, 500.0)]);
        check_shape(&contacts);
        assert_eq!(contacts.last().unwrap().ms, MIN_HOLD_MS);
    }

    #[test]
    fn a_swipe_moves_evenly_and_ends_where_asked() {
        let contacts = plan(&[point(0.0, 1.0, 100.0), point(1.0, 0.0, 270.0)]);
        check_shape(&contacts);
        // Down, ten moves 17 ms apart, up.
        assert_eq!(contacts.len(), 12);
        assert_eq!(
            contacts[5],
            Contact {
                ms: 85.0,
                phase: Phase::Move,
                x: 0.5,
                y: 0.5
            }
        );
        assert_eq!(
            contacts[10],
            Contact {
                ms: 170.0,
                phase: Phase::Move,
                x: 1.0,
                y: 0.0
            }
        );
        assert_eq!(contacts[11].ms, 170.0);
    }

    #[test]
    fn corners_are_passed_through_at_their_times() {
        let contacts = plan(&[
            point(0.0, 0.0, 0.0),
            point(0.4, 0.0, 100.0),
            point(0.4, 0.8, 200.0),
        ]);
        check_shape(&contacts);
        assert!(contacts
            .iter()
            .any(|c| c.ms == 100.0 && (c.x, c.y) == (0.4, 0.0)));
        assert_eq!(contacts.last().unwrap().y, 0.8);
    }

    #[test]
    fn points_closer_than_a_step_are_thinned_but_the_end_is_kept() {
        let points: Vec<Point> = (0..=20)
            .map(|i| point(f64::from(i) / 20.0, 0.5, f64::from(i) * 5.0))
            .collect();
        let contacts = plan(&points);
        check_shape(&contacts);
        assert!(contacts.len() < 10);
        assert_eq!(contacts.last().unwrap().x, 1.0);
        let quick = plan(&[
            point(0.0, 0.0, 0.0),
            point(0.0, 0.0, 49.0),
            point(1.0, 1.0, 50.0),
        ]);
        check_shape(&quick);
        assert_eq!(quick[quick.len() - 2].x, 1.0);
    }

    #[test]
    fn only_a_swipe_up_from_the_bottom_is_an_edge_gesture() {
        let swipe = |from: f64, to: f64| [point(0.5, from, 0.0), point(0.5, to, 150.0)];
        assert!(from_bottom_edge(&swipe(0.99, 0.5)));
        // A tap on a tab bar, and a scroll from higher up.
        assert!(!from_bottom_edge(&swipe(0.97, 0.97)));
        assert!(!from_bottom_edge(&swipe(0.9, 0.3)));
        assert!(!from_bottom_edge(&[]));
    }

    #[test]
    fn nothing_for_no_points() {
        assert!(plan(&[]).is_empty());
    }
}
