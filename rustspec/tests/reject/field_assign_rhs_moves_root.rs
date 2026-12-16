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
    let mut p = P { d: D { id: 1 }, k: 2 };
    p.k = {
        let q = p;
        5
    };
}
