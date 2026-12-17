struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct P {
    a: D,
    b: D,
}

// Assigning a field drops the field's old value only.
fn main() {
    let mut p = P { a: D { id: 1 }, b: D { id: 2 } };
    p.b = D { id: 3 };
    println!("{}", 0);
}
