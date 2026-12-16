struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn f(p: D) {
    let a = D { id: 2 };
    let b = D { id: 3 };
}

// The body's locals are dropped before the parameters.
fn main() {
    f(D { id: 1 });
    println!("{}", 0);
}
