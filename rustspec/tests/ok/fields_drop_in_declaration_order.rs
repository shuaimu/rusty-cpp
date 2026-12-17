struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct P {
    x: D,
    y: D,
    z: D,
}

// Fields are dropped in declaration order, whatever order the literal used.
fn main() {
    let p = P { z: D { id: 3 }, x: D { id: 1 }, y: D { id: 2 } };
    println!("{}", 0);
}
