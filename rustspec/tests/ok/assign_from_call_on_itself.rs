struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn bump(d: D) -> D {
    D { id: d.id + 1 }
}

// `x = f(x)`: x is moved into f, so the assignment drops nothing.
fn main() {
    let mut x = D { id: 1 };
    x = bump(x);
    x = bump(x);
    println!("{}", 0);
}
