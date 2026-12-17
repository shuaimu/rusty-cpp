struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct P {
    d: D,
    k: i32,
}

fn main() {
    let mut p = P { d: D { id: 1 }, k: 1 };
    let q = p;
    p.k = 5;
}
